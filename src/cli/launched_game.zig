//! The `zigame` subcommands for the launcher rule: an executable with a payload or a
//! `zigame-launch.json` beside it is a packaged game and plays itself, with its background update
//! check. Split out of `commands.zig`, whose `execute` dispatches here; each command opens a
//! `Session`, calls an op or two, prints the result and exits.
const std = @import("std");
const args_mod = @import("args.zig");
const child_run = @import("../util/child_run.zig");
const commands = @import("commands.zig");
const package = @import("../package/package.zig");
const project_mod = @import("../project/project.zig");
const standalone = @import("../runtime/standalone.zig");

const Allocator = std.mem.Allocator;
const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;

/// True when this process should play a packaged game if a launch file sits
/// next to it: no subcommand at all (a double-clicked executable) and none of
/// the editor's own flags, which only a developer running the engine passes.
/// `--headless` and `--seconds` are allowed through — they are how a test runs
/// a packaged game and has it exit.
pub fn isLauncherInvocation(invocation: Invocation) bool {
    return invocation.implicit and !invocation.demo and invocation.say == null and invocation.port == null;
}

/// **The launcher rule** (docs/PACKAGING.md), in two forms and this order:
///
///   1. a payload appended to this executable (`build --single-file`) — it is
///      unpacked once into the user's data directory and played from there;
///   2. a `zigame-launch.json` next to this executable (the folder bundle).
///
/// A single-file game prefers its own payload: what it carries is what it is,
/// whatever happens to sit in the folder it was copied into. Returns null when
/// neither is there — the plain `zigame` binary, which then carries on as the
/// CLI and the editor.
pub fn runLaunchedGame(init: std.process.Init, invocation: Invocation, out: *Writer) !?u8 {
    // The updater's step 1, "before anything else" (`update.zig`): swap in a
    // build staged by a *previous* run, and sweep the `.old` a swap before
    // that left behind. This targets wherever the running executable itself
    // sits — the same place regardless of `--single-file` (its unpack folder,
    // below, is a different location the game plays FROM, not the exe's own).
    var exe_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (currentExecutable(init.io, &exe_path_buffer)) |exe| {
        const swap = package.update.applyPendingIn(init.gpa, init.io, exe.dir, exe.name);
        package.update.sweepIn(init.gpa, init.io, exe.dir, exe.name);
        const given = try init.minimal.args.toSlice(init.arena.allocator());
        if (playSwapped(init.gpa, swap, exe.path, given, Starter{ .io = init.io })) |code| return code;
    }

    // The single file unpacked, or the launch file found — and every way that
    // cannot go on (a damaged or cut-short file, a launch file that is not
    // ours, a game folder left behind) TOLD to the player, never a fall
    // through to the editor: a line on stdout and, unless headless, a message
    // box titled with the game's name, since a GUI launcher has no console
    // (`package/launcher.zig`, docs/PACKAGING.md -> "When a game cannot start").
    const teller = launcherTeller(invocation, out);
    var started = try package.launcher.start(.{ .allocator = init.gpa, .io = init.io, .teller = teller });
    const play = switch (started) {
        .engine => return null,
        .refused => return exit_failure,
        .play => |*ready| ready,
    };
    defer play.deinit(init.gpa);
    const found = &play.found;

    // A shipped game does not narrate its frame loop to a console.
    package.console_log.setStderrLevel(.warn);
    // …and it does not write into its own bundle either: from here on every
    // project this process opens is read-only.
    project_mod.setSideFilesDefault(false);

    // The updater's step 2, "beside" play, never before it (`update.zig`): a
    // launch file with no `update` block never touches this at all.
    if (currentExecutable(init.io, &exe_path_buffer)) |exe| startUpdateCheck(exe.dir, found.config());

    out.flush() catch {};
    _ = standalone.runLaunched(init.gpa, init.io, found, .{
        .headless = invocation.headless,
        .seconds = invocation.seconds,
    }) catch |err| {
        const title = play.title();
        switch (err) {
            error.NotAProject, error.FileNotFound, error.NotDir => teller.refuse(title, "This game's files are missing: {s} names {s}, which cannot be opened ({s}). Keep the game's files together, or download it again.", .{ package.launch.file_name, found.project_dir, @errorName(err) }),
            error.WindowCreate, error.DeviceCreate => teller.refuse(title, "{s} could not open its window ({s}); this computer's graphics driver may need an update.", .{ title, @errorName(err) }),
            error.SceneNotLoaded => teller.refuse(title, "{s} cannot start: its first scene could not be read. Download the game again.", .{title}),
            else => teller.refuse(title, "{s} stopped because of an error ({s}).", .{ title, @errorName(err) }),
        }
        return exit_failure;
    };
    return exit_ok;
}

/// After a swap this process is the old version's program, and the game beside
/// it the new version's. So the new version's program plays it, with the engine
/// it was made with: `program`, with the arguments this one was `given`.
/// Returns its exit code. Null when this process plays: nothing was swapped,
/// the new program does not start, or it would swap the same version in again
/// (`Swap.settled`) and never come to play.
pub fn playSwapped(allocator: Allocator, swap: package.update.Swap, program: []const u8, given: []const []const u8, starter: anytype) ?u8 {
    if (!swap.swapped or !swap.settled) return null;
    const argv = allocator.alloc([]const u8, @max(given.len, 1)) catch return null;
    defer allocator.free(argv);
    argv[0] = program;
    if (given.len > 1) @memcpy(argv[1..], given[1..]);
    return starter.start(argv) catch |err| {
        std.log.scoped(.update).warn("{s} was not started ({s}); the old program plays the new version this once", .{ program, @errorName(err) });
        return null;
    };
}

/// This process becomes the program. Windows cannot do that: there this one
/// waits for it and ends as it ended, so whoever started the game still sees it
/// run.
const Starter = struct {
    io: std.Io,

    fn start(self: Starter, argv: []const []const u8) anyerror!u8 {
        if (std.process.can_replace) return std.process.replace(self.io, .{ .argv = argv });
        var child = try child_run.start(self.io, .{ .argv = argv });
        // It plays now: whatever happens to the wait, this process does not play too.
        const term = child.wait(self.io) catch return exit_failure;
        return switch (term) {
            .exited => |code| code,
            else => exit_failure,
        };
    }
};

/// How a packaged game's start-up failure reaches the player: stdout, and a
/// message box unless the run is `--headless` (nobody is watching one, and a
/// modal box would hang it) — `package/launcher.zig`.
pub fn launcherTeller(invocation: Invocation, out: *Writer) package.launcher.Teller {
    return .{ .out = out, .interactive = !invocation.headless };
}

/// The running executable's own directory and file name (borrowed from
/// `buffer`) — where an update gets swapped in, independent of
/// `--single-file`'s separate unpack folder (`package.single_file.
/// prepareSelf`'s `dir` is where the game is PLAYED from; this is where the
/// executable ITSELF sits, which is what a swap renames). Null when the OS
/// will not say (`ExePathUnavailable`); the updater is then simply skipped,
/// never a reason to refuse to play.
pub fn currentExecutable(io: std.Io, buffer: *[std.Io.Dir.max_path_bytes]u8) ?struct { path: []const u8, dir: []const u8, name: []const u8 } {
    const length = std.process.executablePath(io, buffer) catch return null;
    const path = buffer[0..length];
    return .{ .path = path, .dir = std.fs.path.dirname(path) orelse path, .name = std.fs.path.basename(path) };
}

/// Best-effort background update check + stage (`update.zig`'s "2. play"):
/// started right beside the window opening, on its own OS thread, so a slow
/// or unreachable server can never delay a frame. A launch file with no
/// `update` block returns immediately without spawning anything — the
/// no-network default holds even at this seam.
///
/// The worker owns copies of everything it touches AND its own allocator and
/// `Io` (`UpdateCheckWorker`), entirely independent of `init.gpa`/`init.io`.
/// Not just because `found`/`exe_dir` do not outlive this call (the game may
/// close its window, and free them, while a slow download is still in
/// flight) — `init.gpa` is a leak-checking allocator whose `deinit` runs as
/// part of the process shutting down once `main` returns, and nothing stops
/// that from racing a still-running detached thread still allocating through
/// it: found the hard way against a real local server (SafeAllocator "leaked"
/// reports followed by a segfault, the download still short of `stage`'s
/// marker when the window closed — docs/PACKAGING.md → "Updates"). Nothing is
/// joined — a best-effort check that outlives the game it is checking for is
/// simply abandoned, its own resources with it, when the process exits.
///
/// The decision and the check are `package.update.LaunchCheck`: null (no
/// thread at all) for no update block, an empty URL or an empty public key
/// (that one logged), and otherwise `runForLaunch`, which verifies the
/// manifest's signature before anything is downloaded. The worker used to call
/// `update.run` with an empty key turned into null, which checked NOTHING.
fn startUpdateCheck(exe_dir: []const u8, config: *const package.launch.Config) void {
    const allocator = std.heap.page_allocator;
    const job = (package.update.LaunchCheck.init(allocator, exe_dir, config) catch return) orelse return;
    const worker = allocator.create(UpdateCheckWorker) catch {
        var unused = job;
        unused.deinit(allocator);
        return;
    };
    worker.* = UpdateCheckWorker.init(job);
    const thread = std.Thread.spawn(.{}, UpdateCheckWorker.run, .{worker}) catch |err| {
        std.log.scoped(.update).warn("update check not started: {s}", .{@errorName(err)});
        worker.deinit();
        allocator.destroy(worker);
        return;
    };
    thread.detach();
}

/// Everything `startUpdateCheck` hands to its own thread: the launch file's
/// update block copied with `std.heap.page_allocator` (`LaunchCheck`, so the
/// worker never reads memory the caller might have freed, and never touches
/// the process's own leak-checking allocator from a thread that may outlive
/// it), plus a private `Io` the worker creates and tears down itself.
const UpdateCheckWorker = struct {
    job: package.update.LaunchCheck,
    threaded_io: std.Io.Threaded,

    fn init(job: package.update.LaunchCheck) UpdateCheckWorker {
        return .{
            .job = job,
            // A real (not `init_single_threaded`) Io: `HttpFetcher` races the
            // request against a timer over `Io.Select`,
            // which needs a spare unit of concurrency to actually race —
            // without one it silently falls back to an unbounded fetch.
            .threaded_io = .init(std.heap.page_allocator, .{}),
        };
    }

    fn deinit(self: *UpdateCheckWorker) void {
        self.threaded_io.deinit();
        self.job.deinit(std.heap.page_allocator);
        self.* = undefined;
    }

    fn run(self: *UpdateCheckWorker) void {
        defer {
            self.deinit();
            std.heap.page_allocator.destroy(self);
        }
        const io = self.threaded_io.io();
        var fetcher = package.update.HttpFetcher{ .allocator = std.heap.page_allocator, .io = io };
        _ = self.job.run(std.heap.page_allocator, io, fetcher.fetcher());
    }
};

/// `zigame update-check <dir>`: run exactly the check-and-stage a launched
/// game runs beside play (`update.runForLaunch`) against the `zigame-launch.json`
/// in `<dir>` — a `zigame build` bundle folder, whether or not `--single-file`
/// was also asked for (the folder bundle is always written) — and print what
/// it decided. A verified newer build IS staged under `<dir>/.update/`, same
/// as the real thing; the swap that would put it into play never runs here —
/// that only ever happens on the game's own next start.
pub fn runUpdateCheck(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const dir = invocation.dir.?;
    const maybe = package.launch.findIn(init.gpa, init.io, dir) catch |err| {
        try out.print("zigame: {s}/{s} cannot be used ({s})\n", .{ dir, package.launch.file_name, @errorName(err) });
        return exit_failure;
    };
    var found = maybe orelse {
        try out.print("zigame: no {s} in {s} (run `zigame build` first)\n", .{ package.launch.file_name, dir });
        return exit_failure;
    };
    defer found.deinit(init.gpa);

    const config = found.config();
    try out.print("{s}: installed version {s}", .{ dir, config.version });
    if (config.update) |block| try out.print(", checking {s}", .{block.url});
    try out.writeAll("\n");
    try out.flush();

    var fetcher = package.update.HttpFetcher{ .allocator = init.gpa, .io = init.io };
    const outcome = package.update.runForLaunch(init.gpa, init.io, fetcher.fetcher(), dir, config);
    try out.print("{s}\n", .{outcome.describe()});
    return exit_ok;
}

test {
    _ = @import("launched_game_tests.zig");
}
