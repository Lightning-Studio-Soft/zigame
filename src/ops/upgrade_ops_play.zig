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
//! | what each sample save loses | `saves <copy> check --json`, on an engine that has it (1.1.0 was the first) |
//! | frame time and memory | `bench <copy> --frames 120 --json`, and the most memory its process held |
//!
//! The program started is marked as one zigame started (`ZIGAME_ENGINE_LAUNCH`),
//! so it never hands the copy to another version; it is told the project is
//! trusted (`ZIGAME_TRUST=1`) only when the person trusts it. A test hands in
//! its own `Player` and starts no engine.
const std = @import("std");
const builtin = @import("builtin");
const upgrade = @import("../project/upgrade.zig");
const sample = @import("../save/sample.zig");
const save_mod = @import("../save/save.zig");
const files_mod = @import("../project/upgrade_files.zig");
const json_patch = @import("../project/json_patch.zig");
const manifest_mod = @import("../project/manifest.zig");
const engine_store = @import("../package/engine_store.zig");
const engine_start = @import("../package/engine_store_start.zig");
const program_path = @import("../util/program_path.zig");
const tied_child = @import("../util/tied_child.zig");
const whole_file = @import("../util/whole_file.zig");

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

/// What starts another version's program: `runProgram`, or a test's stand-in.
pub const Runner = struct {
    context: *anyopaque,
    runFn: *const fn (context: *anyopaque, arena: Allocator, argv: []const []const u8, cwd: []const u8, environ: *const std.process.Environ.Map, stop: Stop) Allocator.Error!Ran,
};

/// True from another thread: end the program that runs. Null for one that
/// only its time ends.
pub const Stop = files_mod.Stop;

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
        var engine: Engine = .{ .arena = arena, .io = io, .request = request, .environ = try environFor(arena, request.trusted) };
        Dir.cwd().createDirPath(io, request.out) catch {};
        var record: upgrade.Record = .{ .engine = request.version };
        // Before the game is played, and saves.
        record.saves = try engine.saves();
        try engine.pictures(&record);
        try engine.screens(&record);
        record.tests = try engine.tests();
        record.replays = try engine.replays();
        record.bench = try engine.bench();
        return record;
    }
};

/// The environment the engine is started with: this one, marked. The engine
/// plays the project and every recording itself, whatever version either
/// names.
pub fn environFor(arena: Allocator, trusted: bool) Allocator.Error!std.process.Environ.Map {
    var environ: std.process.Environ.Map = if (builtin.os.tag == .windows)
        (try program_path.childEnviron(arena)) orelse .init(arena)
    else if (std.Options.debug_threaded_io) |process_io|
        process_io.environ.process_environ.createMap(arena) catch return error.OutOfMemory
    else
        .init(arena);
    var id_buffer: [20]u8 = undefined;
    try environ.put(engine_start.launch_env, std.fmt.bufPrint(&id_buffer, "{d}", .{engine_start.ownId()}) catch unreachable);
    try environ.put(engine_start.this_engine_env, "1");
    if (trusted) try environ.put("ZIGAME_TRUST", "1") else _ = environ.swapRemove("ZIGAME_TRUST");
    return environ;
}

/// What one command printed and how it ended.
pub const Ran = struct {
    ok: bool,
    /// The end of each, when it was more than `max_stdout` or `max_stderr`.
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
        return runProgram(self.arena, self.io, argv, self.request.dir, &self.environ, seconds, self.request.cancelled);
    }

    fn pictures(self: *Engine, record: *upgrade.Record) Allocator.Error!void {
        const every = try listUnder(self.arena, self.io, self.request.dir, "scenes", ".json");
        const scenes = every[0..@min(every.len, max_scenes)];
        record.unpictured = every[scenes.len..];
        const manifest_path = try std.fs.path.join(self.arena, &.{ self.request.dir, manifest_mod.file_name });
        const original = Dir.cwd().readFileAlloc(self.io, manifest_path, self.arena, .limited(manifest_mod.max_bytes)) catch {
            record.pictures = try self.arena.dupe(upgrade.Picture, &.{.{ .scene = manifest_mod.file_name, .problem = "the copy has no project.json" }});
            return;
        };
        // The copy's `project.json` as it was, whatever happens below.
        defer whole_file.replace(self.io, manifest_path, original, .{}) catch |err| log.warn("upgrade: the copy's project.json was not put back: {s}", .{@errorName(err)});
        var found: std.ArrayList(upgrade.Picture) = .empty;
        for (scenes, 0..) |scene, index| {
            const patch = try std.fmt.allocPrint(self.arena, "{{\"default_scene\":{f}}}", .{std.json.fmt(scene, .{})});
            const switched = json_patch.mergeBytes(self.arena, original, patch) catch {
                try found.append(self.arena, .{ .scene = scene, .problem = "project.json does not parse" });
                continue;
            };
            whole_file.replace(self.io, manifest_path, switched, .{}) catch {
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
        record.pictures = found.items;
    }

    fn screens(self: *Engine, record: *upgrade.Record) Allocator.Error!void {
        const listed = try self.run(&.{ "screen", self.request.dir, "ls", "--json" }, 60);
        const names = (if (listed.ok) parseScreenNames(self.arena, listed.stdout) else null) orelse {
            record.screens_problem = if (listed.ok) unread else listed.problem;
            return;
        };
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
        record.screens = found.items;
    }

    fn tests(self: *Engine) Allocator.Error!?upgrade.Tests {
        const folder = try std.fs.path.join(self.arena, &.{ self.request.dir, "tests" });
        if (!isDir(self.io, folder)) return null;
        // A failing test ends the command with 1; what it printed is the answer.
        const ran = try self.run(&.{ "test", self.request.dir, "--json" }, 900);
        if (parseTests(self.arena, ran.stdout)) |cases| return .{ .cases = cases };
        return .{ .problem = if (ran.problem.len > 0) ran.problem else unread };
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

    fn saves(self: *Engine) Allocator.Error!?upgrade.Saves {
        if (!hasSaves(self.request.version)) return null;
        const samples = try listUnder(self.arena, self.io, self.request.dir, sample.folder, ".json");
        if (samples.len == 0) {
            const slots = try listUnder(self.arena, self.io, self.request.dir, save_mod.dir_name, ".json");
            var games: usize = 0;
            for (slots) |path| games += @intFromBool(save_mod.slotFromFileName(std.fs.path.basenamePosix(path)) != null);
            return if (games == 0) null else .{ .unkept = games };
        }
        // One that does not load whole ends the command with 1; what it
        // printed is the answer.
        const ran = try self.run(&.{ "saves", self.request.dir, "check", "--json" }, 900);
        if (parseSaves(self.arena, ran.stdout)) |checks| return .{ .samples = checks };
        return .{ .problem = if (ran.problem.len > 0) ran.problem else unread };
    }

    fn bench(self: *Engine) Allocator.Error!?upgrade.Bench {
        const ran = try self.run(&.{ "bench", self.request.dir, "--frames", bench_frames, "--json" }, 300);
        var result = parseBench(self.arena, ran.stdout) orelse return .{ .problem = if (ran.problem.len > 0) ran.problem else unread };
        result.peak_bytes = ran.peak_bytes;
        return result;
    }
};

/// Why a command that ended well says nothing.
const unread = "its answer did not parse";

/// What is kept of an answer: the digests of three hours of play. A game's
/// scripts may print as much as they like while an engine plays it.
const max_stdout = 16 << 20;
/// What is kept of the log, for its last words.
const max_stderr = 64 << 10;
/// How long a program that says nothing runs on after it is told to stop.
const stop_look_ms = 50;

/// **Run one program and read what it prints**, waiting at most `seconds`: the
/// one place that starts another version's. It ends with this process
/// (`tied_child.zig`), and at once when `stop` says so or the editor closes. A
/// program that does not start, or is ended before it is done, is a `problem`,
/// never an error.
pub fn runProgram(arena: Allocator, io: std.Io, argv: []const []const u8, cwd: []const u8, environ: *const std.process.Environ.Map, seconds: i64, stop: Stop) Allocator.Error!Ran {
    var tied = tied_child.spawn(arena, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = environ,
        .stdout = .pipe,
        .stderr = .pipe,
        .request_resource_usage_statistics = true,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // The editor is closing.
        error.Canceled => .{ .ok = false, .problem = "stopped" },
        else => .{ .ok = false, .problem = try std.fmt.allocPrint(arena, "{s} did not start: {s}", .{ std.fs.path.basename(argv[0]), @errorName(err) }) },
    };
    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    // Not of the arena: a buffer that grows beside another one is a new one
    // each time, and an arena keeps them all.
    reader.init(std.heap.page_allocator, io, buffer.toStreams(), &.{ tied.child.stdout.?, tied.child.stderr.? });
    defer reader.deinit();
    // Before the reader goes: on Windows it waits until each read has ended, and
    // those of a program that prints nothing end with the program.
    defer tied.kill(io);
    const started = std.Io.Timestamp.now(io, .awake);
    while (true) {
        if (stop) |flag| if (flag.load(.acquire)) return .{ .ok = false, .problem = "stopped" };
        if (started.durationTo(std.Io.Timestamp.now(io, .awake)).toSeconds() >= seconds) {
            return .{ .ok = false, .problem = try std.fmt.allocPrint(arena, "it took longer than {d} s and was stopped", .{seconds}) };
        }
        reader.fill(64, .{ .duration = .{ .raw = .fromMilliseconds(stop_look_ms), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => continue,
            error.EndOfStream => break,
            else => return .{ .ok = false, .problem = try std.fmt.allocPrint(arena, "its output could not be read: {s}", .{@errorName(err)}) },
        };
        keepEnd(reader.reader(0), max_stdout);
        keepEnd(reader.reader(1), max_stderr);
    }
    const term = tied.wait(io) catch |err| return .{ .ok = false, .problem = try std.fmt.allocPrint(arena, "it could not be waited for: {s}", .{@errorName(err)}) };
    const stdout = try arena.dupe(u8, reader.reader(0).buffered());
    const stderr = try arena.dupe(u8, reader.reader(1).buffered());
    const peak: u64 = tied.child.resource_usage_statistics.getMaxRss() orelse 0;
    const ok = term == .exited and term.exited == 0;
    return .{
        .ok = ok,
        .stdout = stdout,
        .stderr = stderr,
        .peak_bytes = peak,
        .problem = if (ok) "" else try lastWords(arena, term, stdout, stderr),
    };
}

/// Let go of all but the last `most` bytes that `reader` holds, once it holds
/// twice as much.
fn keepEnd(reader: *std.Io.Reader, most: usize) void {
    const held = reader.bufferedLen();
    if (held > 2 * most) reader.toss(held - most);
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

/// **The JSON a command printed last**, which is its answer. A build says its
/// words before it, and a game's own scripts whatever they like while the game
/// is played, braces too: so it is looked for from the end, at the start of a
/// line, where every zigame since 1.0.0 begins it.
fn answerIn(comptime Answer: type, arena: Allocator, text: []const u8) ?Answer {
    const opens: u8 = if (@typeInfo(Answer) == .pointer) '[' else '{';
    var end = text.len;
    var tries: usize = 0;
    while (std.mem.lastIndexOfScalar(u8, text[0..end], opens)) |at| : (end = at) {
        if (at > 0 and text[at - 1] != '\n') continue;
        if (valueAt(Answer, arena, text[at..])) |answer| return answer;
        tries += 1;
        if (tries == most_lines) break;
    }
    // Behind a word whose line did not end.
    const first = std.mem.indexOfScalar(u8, text, opens) orelse return null;
    return valueAt(Answer, arena, text[first..]);
}

/// Lines behind the answer that begin as one does: more than a game prints
/// while it ends, and few enough to read each to the end.
const most_lines = 64;

/// The value that `text` begins with, whatever is behind it.
fn valueAt(comptime Value: type, arena: Allocator, text: []const u8) ?Value {
    var scanner: std.json.Scanner = .initCompleteInput(arena, text);
    return std.json.innerParse(Value, arena, &scanner, .{ .ignore_unknown_fields = true, .allocate = .alloc_always, .max_value_len = text.len }) catch null;
}

/// `screen <dir> ls --json`: the names, in its order.
pub fn parseScreenNames(arena: Allocator, text: []const u8) ?[]const []const u8 {
    const Row = struct { name: []const u8 };
    const rows = answerIn([]const Row, arena, text) orelse return null;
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
    const laid = answerIn(Laid, arena, text) orelse return null;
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
    const run = answerIn(Run, arena, text) orelse return null;
    const cases = arena.alloc(upgrade.Case, run.cases.len) catch return null;
    for (run.cases, cases) |from, *case| case.* = .{
        .name = from.name,
        .file = from.file,
        .outcome = std.meta.stringToEnum(upgrade.Outcome, from.outcome) orelse .failed,
        .message = from.message,
    };
    return cases;
}

/// Whether that version has `zigame saves`: 1.1.0 is the first released one,
/// and this zigame has it whatever it is called.
pub fn hasSaves(version: []const u8) bool {
    return std.mem.eql(u8, version, manifest_mod.engine_version) or engine_store.versionOrder(version, "1.1.0") != .lt;
}

/// `saves <dir> check --json`: what each sample came to.
pub fn parseSaves(arena: Allocator, text: []const u8) ?[]const sample.Check {
    const Answer = struct { samples: []const sample.Check };
    const answer = answerIn(Answer, arena, text) orelse return null;
    return answer.samples;
}

/// `run <dir> --headless --replay <file> --digest`, for the record: a run
/// that ended early still shows the digests it printed.
pub fn parseReplay(arena: Allocator, name: []const u8, text: []const u8) upgrade.Replay {
    const said = linesOfReplay(arena, text);
    return .{ .name = name, .digests = said.digests, .frames = said.digests.len, .left_recording = said.left_at };
}

/// What `zigame run <dir> --headless --replay <file>` printed.
pub const ReplaySaid = struct {
    /// Frames stepped; 0 until its last line says.
    frames: u64 = 0,
    final_digest: u64 = 0,
    /// The first frame that was not the recorded one, what it computed there
    /// and what the recording has.
    left_at: ?u64 = null,
    computed: ?u64 = null,
    recorded: ?u64 = null,
    project_changed: bool = false,
    skipped_inputs: u32 = 0,
    /// One a frame, with `--digest`.
    digests: []const u64 = &.{},
};

/// The same as an answer: null unless it says how the recording ended, which
/// every zigame since 1.0.0 does with `replayed N frames of <file>; final
/// digest <hex>`.
pub fn readReplay(arena: Allocator, text: []const u8) ?ReplaySaid {
    const said = linesOfReplay(arena, text);
    return if (said.frames == 0) null else said;
}

fn linesOfReplay(arena: Allocator, text: []const u8) ReplaySaid {
    var said: ReplaySaid = .{};
    var digests: std.ArrayList(u64) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (after(line, "replayed ")) |rest| {
            const count = leading(rest) orelse continue;
            const mark = "; final digest ";
            const at = std.mem.lastIndexOf(u8, rest, mark) orelse continue;
            said.final_digest = std.fmt.parseInt(u64, rest[at + mark.len ..], 16) catch continue;
            said.frames = count;
        } else if (after(line, "frame ")) |rest| {
            // `frame N: digest <hex>, the recording says <hex>`
            const mark = ", the recording says ";
            const at = std.mem.indexOf(u8, rest, mark) orelse continue;
            const digest = std.mem.indexOf(u8, rest[0..at], ": digest ") orelse continue;
            said.left_at = leading(rest) orelse continue;
            said.computed = std.fmt.parseInt(u64, rest[digest + ": digest ".len .. at], 16) catch null;
            said.recorded = std.fmt.parseInt(u64, rest[at + mark.len ..], 16) catch null;
        } else if (after(line, "note: ")) |rest| {
            if (std.mem.indexOf(u8, rest, "different project bytes") != null) said.project_changed = true;
            if (std.mem.indexOf(u8, rest, "could not be injected") != null) said.skipped_inputs = std.math.cast(u32, leading(rest) orelse 0) orelse std.math.maxInt(u32);
        } else {
            const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            const frame = std.fmt.parseInt(u64, line[0..space], 10) catch continue;
            const digest = std.fmt.parseInt(u64, line[space + 1 ..], 16) catch continue;
            if (frame != digests.items.len) continue;
            digests.append(arena, digest) catch break;
        }
    }
    said.digests = digests.items;
    return said;
}

fn after(line: []const u8, start: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, line, start)) line[start.len..] else null;
}

/// The number `text` begins with.
fn leading(text: []const u8) ?u64 {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return std.fmt.parseInt(u64, text[0..end], 10) catch null;
}

/// `bench <dir> --json`.
pub fn parseBench(arena: Allocator, text: []const u8) ?upgrade.Bench {
    const Answer = struct { frames: u64, ms_per_frame: f64, worst_frame_ms: f64 = 0 };
    const answer = answerIn(Answer, arena, text) orelse return null;
    return .{ .frames = answer.frames, .ms_per_frame = answer.ms_per_frame, .worst_frame_ms = answer.worst_frame_ms };
}

test {
    _ = @import("upgrade_ops_play_tests.zig");
}
