//! **Play-test files run side by side** (docs/TESTING.md → "Files side by
//! side"). A suite used to take as long as all its cases one after another: a
//! game with thirteen had `zigame check` busy for 22 s on an otherwise idle
//! machine. A test file already has a Lua state of its own and starts from the
//! same scene whatever ran before it, so whole files can run anywhere: this
//! file runs some of them in more `zigame test` processes. Processes, not
//! threads, because a world, its physics and its fonts share globals.
//!
//! - **The run goes on as before**, through the files in order, in its own
//!   session. Only when it is still going after `patience_ms` do helpers start,
//!   each taking files from the other end, one process a file. A short suite
//!   starts none.
//! - **The results are the suite's**: in the files' order, each case as its
//!   process reported it (`zigame test --json`). A file whose process could not
//!   say is run again by the run itself.
//! - **Who shares**: a host that set `Host.exe_path` (the CLI, the editor, a
//!   lane's worker), a project without native code whose scripts save nothing
//!   to disk (two runs would write the same slot), and files that stand alone
//!   (`test_runner.filesStandAlone`).
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const blocking_io = @import("../util/blocking_io.zig");
const child_run = @import("../util/child_run.zig");
const test_runner = @import("../harness/test_runner.zig");
const engine_store_start = @import("../package/engine_store_start.zig");
const log = @import("../util/log.zig").scoped(.ops);
const folder_walk = @import("../util/folder_walk.zig");

const Allocator = std.mem.Allocator;

/// Files in other processes at once, whatever the machine.
pub const max_helpers = 4;
/// How long a run goes on alone before it asks for help: opening the project
/// again costs a helper a few tenths of a second.
pub const patience_ms: u32 = 400;
const max_report_bytes = 64 << 20;

/// Helper processes ever started (tests count them).
pub var started_count: std.atomic.Value(u64) = .init(0);

/// How many helpers a machine with `cores` gives a run: half of the cores,
/// less the run's own.
pub fn helpersFor(cores: usize) usize {
    return std.math.clamp(cores / 2, 1, max_helpers + 1) - 1;
}

/// What a child process is started with.
pub const Command = struct {
    /// This executable.
    exe_path: []const u8,
    root: []const u8,
    /// Project-relative folder of the test files.
    dir: []const u8,
    filter: []const u8 = "",
    /// The scene the run starts from (project-relative); null is the project's own.
    scene: ?[]const u8 = null,
    /// The run it helps has nothing to draw with: a test that asks about a
    /// picture is skipped. A script's photo is taken all the same.
    no_pictures: bool = false,
    /// `TestRunRequest.make_golden`.
    make_golden: bool = true,
    /// What the process sees; null inherits this one's (a test hands in its own).
    environ: ?*const std.process.Environ.Map = null,
};

/// Runs one file somewhere else and answers its `--json` report, allocated
/// with `allocator`. The real one is a child process; a test hands in its own.
pub const Launch = *const fn (allocator: Allocator, io: std.Io, command: Command, file: []const u8) anyerror![]u8;

/// `zigame test <root> <dir>/<file> --json`, to its end.
pub fn launchProcess(allocator: Allocator, io: std.Io, command: Command, file: []const u8) anyerror![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ command.exe_path, "test", command.root, try std.fmt.allocPrint(arena, "{s}/{s}", .{ command.dir, file }), "--json" });
    // This zigame has the project open, so its tests are this zigame's too,
    // whatever version the project names.
    try argv.append(arena, engine_store_start.this_engine_flag);
    if (command.filter.len != 0) try argv.appendSlice(arena, &.{ "--filter", command.filter });
    if (command.scene) |scene| try argv.appendSlice(arena, &.{ "--scene", scene });
    if (command.no_pictures) try argv.append(arena, "--no-pictures");
    if (!command.make_golden) try argv.append(arena, "--no-new-golden");
    // Whether this folder's own code may run is this session's to know, and
    // building it is never an agent's call (D30 (7)).
    try argv.append(arena, "--no-native");
    const result = try child_run.run(allocator, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(max_report_bytes),
        .stderr_limit = .limited(64 << 20),
        .create_no_window = true,
        .environ_map = command.environ,
    });
    defer allocator.free(result.stderr);
    var level: std.log.Level = .info;
    var lines = std.mem.splitScalar(u8, result.stderr, '\n');
    while (lines.next()) |line| if (line.len != 0) passOn(&level, line);
    return result.stdout;
}

/// One line a helper logged, in this process's own log: what a test prints is
/// read where it always was. `level` is the last line's, for a message that
/// goes on over several.
fn passOn(level: *std.log.Level, line: []const u8) void {
    const text = splitLevel(level, line);
    switch (level.*) {
        .err => log.err("{s}", .{text}),
        .warn => log.warn("{s}", .{text}),
        .info => log.info("{s}", .{text}),
        .debug => log.debug("{s}", .{text}),
    }
}

/// `warning(scripts): low` as its level and `(scripts): low`.
pub fn splitLevel(level: *std.log.Level, line: []const u8) []const u8 {
    const words = [_]struct { std.log.Level, []const u8 }{ .{ .err, "error" }, .{ .warn, "warning" }, .{ .info, "info" }, .{ .debug, "debug" } };
    for (words) |pair| {
        const candidate, const word = pair;
        if (!std.mem.startsWith(u8, line, word) or line.len == word.len) continue;
        switch (line[word.len]) {
            '(' => {},
            ':' => {
                level.* = candidate;
                return std.mem.trimStart(u8, line[word.len + 1 ..], " ");
            },
            else => continue,
        }
        level.* = candidate;
        return line[word.len..];
    }
    return line;
}

/// One run's helpers. Lives on the stack of the run that asks for them; its
/// address is held by the threads until `deinit`.
pub const Children = struct {
    io: std.Io,
    command: Command,
    launch: Launch = launchProcess,
    helpers: usize,
    patience_ms: u32 = patience_ms,

    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    files: []File = &.{},
    /// The run is over or failed: take no more files.
    over: bool = false,
    threads: [max_helpers]Thread = undefined,
    thread_count: usize = 0,
    /// The report texts and the file list. Every worker thread allocates here.
    const gpa = std.heap.page_allocator;

    const Thread = if (builtin.single_threaded) void else std.Thread;
    const File = struct {
        /// The caller's, alive until `deinit`.
        name: []const u8,
        state: State = .waiting,
        report: ?[]u8 = null,
    };
    const State = enum { waiting, taken_here, taken_away, finished };

    pub fn deinit(self: *Children) void {
        self.mutex.lockUncancelable(self.io);
        self.over = true;
        self.changed.broadcast(self.io);
        self.mutex.unlock(self.io);
        if (comptime !builtin.single_threaded) {
            for (self.threads[0..self.thread_count]) |thread| thread.join();
        }
        for (self.files) |file| if (file.report) |text| gpa.free(text);
        if (self.files.len != 0) gpa.free(self.files);
        self.files = &.{};
    }

    pub fn helper(self: *Children) test_runner.Helper {
        return .{ .ctx = self, .vtable = &helper_vtable };
    }

    const helper_vtable: test_runner.Helper.VTable = .{ .start = startFiles, .claim = claimFile, .collect = collectFile };

    fn from(ctx: *anyopaque) *Children {
        return @ptrCast(@alignCast(ctx));
    }

    fn startFiles(ctx: *anyopaque, names: []const []const u8) bool {
        return from(ctx).start(names, names.len - 1);
    }

    /// Share out `names`, at most `most` of them at once. False when no
    /// thread could be had (or wanted).
    pub fn start(self: *Children, names: []const []const u8, most: usize) bool {
        if (comptime builtin.single_threaded) return false;
        const wanted = @min(self.helpers, most, max_helpers);
        if (wanted == 0) return false;
        self.files = gpa.alloc(File, names.len) catch return false;
        for (self.files, names) |*file, name| file.* = .{ .name = name };
        for (self.threads[0..wanted]) |*thread| {
            thread.* = std.Thread.spawn(.{}, helperMain, .{self}) catch break;
            self.thread_count += 1;
        }
        return self.thread_count > 0;
    }

    fn claimFile(ctx: *anyopaque, index: usize) bool {
        const self = from(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.files[index].state != .waiting) return false;
        self.files[index].state = .taken_here;
        return true;
    }

    fn collectFile(ctx: *anyopaque, allocator: Allocator, index: usize) error{OutOfMemory}!?test_runner.FileResult {
        const self = from(ctx);
        const text = self.waitFor(index) orelse return null;
        return parseReport(allocator, text);
    }

    /// Wait for file `index` and answer its report, or null when its process gave none.
    pub fn waitFor(self: *Children, index: usize) ?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.files[index].state != .finished) self.changed.waitUncancelable(self.io, &self.mutex);
        return self.files[index].report;
    }

    /// The last file nobody took: the run itself comes from the front.
    fn takeLast(self: *Children) ?usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.over) return null;
        var index = self.files.len;
        while (index > 0) {
            index -= 1;
            if (self.files[index].state != .waiting) continue;
            self.files[index].state = .taken_away;
            return index;
        }
        return null;
    }

    /// Let the run go on alone for a while. False when it ended meanwhile.
    fn waitPatiently(self: *Children) bool {
        const deadline = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(self.patience_ms), .clock = .awake } }).toDeadline(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.over) self.changed.waitTimeout(self.io, &self.mutex, deadline) catch return true;
        return false;
    }

    fn helperMain(self: *Children) void {
        if (self.patience_ms != 0 and !self.waitPatiently()) return;
        var threaded: std.Io.Threaded = .init(gpa, .{});
        // The child reads the person's settings as this process did.
        blocking_io.inheritProcessEnviron(&threaded);
        defer threaded.deinit();
        while (self.takeLast()) |index| {
            _ = started_count.fetchAdd(1, .monotonic);
            const report: ?[]u8 = self.launch(gpa, threaded.io(), self.command, self.files[index].name) catch |err| blk: {
                log.warn("tests: {s} could not run in a process of its own ({s})", .{ self.files[index].name, @errorName(err) });
                break :blk null;
            };
            self.mutex.lockUncancelable(self.io);
            self.files[index].report = report;
            self.files[index].state = .finished;
            self.changed.broadcast(self.io);
            self.mutex.unlock(self.io);
        }
    }
};

/// What `zigame test --json` prints (`cli/test_commands.zig` `writeTestJson`).
const Report = struct {
    passed: u32,
    failed: u32,
    skipped: u32,
    cases: []const Case,

    const Case = struct {
        name: []const u8,
        file: []const u8,
        outcome: test_runner.Outcome,
        duration_ms: f64,
        message: []const u8,
        frame: u64,
        events: std.json.Value,
    };
};

/// A child's report as the run's own results; null when it is not one (the
/// process died, or said why it could not open the project).
pub fn parseReport(allocator: Allocator, text: []const u8) error{OutOfMemory}!?test_runner.FileResult {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const report = std.json.parseFromSliceLeaky(Report, arena_state.allocator(), text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var cases: std.ArrayList(test_runner.CaseResult) = .empty;
    var result: test_runner.FileResult = .{};
    errdefer {
        result.cases = cases.items;
        for (result.cases) |case| test_runner.freeCase(allocator, case);
        cases.deinit(allocator);
    }
    try cases.ensureTotalCapacityPrecise(allocator, report.cases.len);
    for (report.cases) |case| {
        const name = try allocator.dupe(u8, case.name);
        errdefer allocator.free(name);
        const file = try allocator.dupe(u8, case.file);
        errdefer allocator.free(file);
        const message = try allocator.dupe(u8, case.message);
        errdefer allocator.free(message);
        const events = try std.json.Stringify.valueAlloc(allocator, case.events, .{});
        cases.appendAssumeCapacity(.{
            .name = name,
            .file = file,
            .outcome = case.outcome,
            .message = message,
            .frame = case.frame,
            .duration_ms = case.duration_ms,
            .events_json = events,
        });
    }
    return .{
        .passed = report.passed,
        .failed = report.failed,
        .skipped = report.skipped,
        .cases = try cases.toOwnedSlice(allocator),
    };
}

/// Whether a script of this project writes saves (`zigame.save`): its play
/// tests then share `saves/`, and run one by one.
pub fn projectSaves(allocator: Allocator, io: std.Io, root: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return true;
    defer dir.close(io);
    var walker = dir.walkSelectively(allocator) catch return true;
    defer folder_walk.end(&walker, io);
    while (walker.next(io) catch return true) |entry| {
        if (entry.kind == .directory) {
            // `.git`, `.zigame`, caches: none of them hold a script that runs.
            if (entry.basename.len > 0 and entry.basename[0] != '.') walker.enter(io, entry) catch return true;
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".lua")) continue;
        const source = entry.dir.readFileAlloc(io, entry.basename, allocator, .limited(4 << 20)) catch return true;
        defer allocator.free(source);
        if (std.mem.indexOf(u8, source, ".save") != null) return true;
    }
    return false;
}

test {
    _ = @import("test_children_tests.zig");
}
