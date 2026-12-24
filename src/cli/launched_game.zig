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
const held_file = @import("../util/held_file.zig");
const exit_code = @import("../util/exit_code.zig");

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
    return launch(.{
        .allocator = init.gpa,
        .io = init.io,
        .given = try init.minimal.args.toSlice(init.arena.allocator()),
        .teller = launcherTeller(invocation, out),
    }, Machine{ .init = init, .invocation = invocation });
}

/// What `launch` starts from.
pub const Launch = struct {
    allocator: Allocator,
    io: std.Io,
    /// The arguments this process has.
    given: []const []const u8,
    teller: package.launcher.Teller,
    /// The program, and where a game of one file is unpacked: null for this one
    /// and this machine's own place (`launcher.StartOptions`). A test names both.
    exe_path: ?[]const u8 = null,
    games: ?[]const u8 = null,
};

/// What `launch` does to this machine, behind one door for its tests.
const Machine = struct {
    init: std.process.Init,
    invocation: Invocation,

    /// Another program, in this one's place (`playSwapped`).
    pub fn start(self: Machine, argv: []const []const u8) anyerror!u8 {
        return (Starter{ .io = self.init.io }).start(argv);
    }

    /// From here on this process is the game.
    pub fn becomeTheGame(_: Machine) void {
        // A shipped game does not narrate its frame loop to a console.
        package.console_log.setStderrLevel(.warn);
        // …and it does not write into its own bundle either: from here on every
        // project this process opens is read-only.
        project_mod.setSideFilesDefault(false);
    }

    pub fn check(_: Machine, home: package.update.Home, config: *const package.launch.Config) void {
        startUpdateCheck(home, config);
    }

    pub fn play(self: Machine, found: *const package.launch.Found) anyerror!void {
        _ = try standalone.runLaunched(self.init.gpa, self.init.io, found, .{
            .headless = self.invocation.headless,
            .seconds = self.invocation.seconds,
        });
    }
};

/// `runLaunchedGame`, whose program is started and played by `machine`.
pub fn launch(options: Launch, machine: anytype) !?u8 {
    // This targets wherever the running executable itself sits — the same place
    // regardless of `--single-file` (its unpack folder, below, is a different
    // location the game plays FROM, not the exe's own).
    var exe_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe: ?Program = if (options.exe_path) |path| .at(path) else currentExecutable(options.io, &exe_path_buffer);
    var swap: package.update.Swap = .{};
    if (exe) |program| {
        swap = package.update.applyPendingIn(options.allocator, options.io, program.dir, program.name);
        if (playUpdate(options.allocator, options.io, swap, program.path, options.given, machine)) |code| return code;
    }

    // The single file unpacked, or the launch file found — and every way that
    // cannot go on (a damaged or cut-short file, a launch file that is not
    // ours, a game folder left behind) TOLD to the player, never a fall
    // through to the editor: a line on stdout and, unless headless, a message
    // box titled with the game's name, since a GUI launcher has no console
    // (`package/launcher.zig`, docs/PACKAGING.md -> "When a game cannot start").
    const teller = options.teller;
    var started = try package.launcher.start(.{
        .allocator = options.allocator,
        .io = options.io,
        .teller = teller,
        .exe_path = options.exe_path,
        .games = options.games,
        .updated = swap.swapped,
    });
    const play = switch (started) {
        .engine => return null,
        .refused => return exit_failure,
        .play => |*ready| ready,
    };
    defer play.deinit(options.allocator);
    const found = &play.found;
    machine.becomeTheGame();

    // The updater's step 2, "beside" play, never before it (`update.zig`): a
    // launch file with no `update` block never touches this at all.
    if (exe) |program| {
        machine.check(.{ .exe_dir = program.dir, .one_file = if (play.unpacked != null) program.name else "" }, found.config());
        tellKeptOut(teller, play.title(), program.path, swap);
    }

    teller.out.flush() catch {};
    machine.play(found) catch |err| {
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

/// Tell the player of a version that is downloaded and that something beside their
/// game keeps out (`Swap.in_the_way`): nobody looks into the log, and they would
/// play the old one for ever.
pub fn tellKeptOut(teller: package.launcher.Teller, title: []const u8, program: []const u8, swap: package.update.Swap) void {
    const name = swap.in_the_way orelse return;
    const file = std.fs.path.basename(program);
    teller.tell(title, "Version {s} of this game is downloaded, but cannot be put in place: \"{s}\" in {s} is in its way, and may belong to something else. Move {s} into a folder of its own and start it there: then it updates itself. Until then you play the version you have.", .{ swap.version(), name, std.fs.path.dirname(program) orelse ".", file });
}

/// After `applyPendingIn`: let the version it put in place play (`playSwapped`)
/// and return its exit code. Null when this process plays: there was none, and
/// what the last swap left behind is swept, or its program does not start, and
/// the one before it is back in its place.
pub fn playUpdate(allocator: Allocator, io: std.Io, swap: package.update.Swap, program: []const u8, given: []const []const u8, starter: anytype) ?u8 {
    if (playSwapped(allocator, swap, program, given, starter)) |code| return code;
    const dir = std.fs.path.dirname(program) orelse program;
    const name = std.fs.path.basename(program);
    if (swap.swapped and swap.settled) package.update.takeBack(allocator, io, dir, name, swap) else package.update.sweepIn(allocator, io, dir, name);
    return null;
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
        std.log.scoped(.update).warn("{s} was not started ({s}); the program before it plays", .{ program, @errorName(err) });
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
        var tries: held_file.Tries = .{};
        var child = while (true) {
            break child_run.start(self.io, .{ .argv = argv }) catch |err| if (tries.again(self.io, err)) continue else return err;
        };
        // It plays now: whatever happens to the wait, this process does not play too.
        return exit_code.own(exit_code.wait(self.io, &child) catch return exit_failure);
    }
};

/// How a packaged game's start-up failure reaches the player: stdout, and a
/// message box unless the run is `--headless` (nobody is watching one, and a
/// modal box would hang it) — `package/launcher.zig`.
pub fn launcherTeller(invocation: Invocation, out: *Writer) package.launcher.Teller {
    return .{ .out = out, .interactive = !invocation.headless };
}

/// A program's path, the folder it is in and its file name there.
pub const Program = struct {
    path: []const u8,
    dir: []const u8,
    name: []const u8,

    fn at(path: []const u8) Program {
        return .{ .path = path, .dir = std.fs.path.dirname(path) orelse path, .name = std.fs.path.basename(path) };
    }
};

/// The running executable's own directory and file name (borrowed from
/// `buffer`) — where an update gets swapped in, independent of
/// `--single-file`'s separate unpack folder (`package.single_file.
/// prepareSelf`'s `dir` is where the game is PLAYED from; this is where the
/// executable ITSELF sits, which is what a swap renames). Null when the OS
/// will not say (`ExePathUnavailable`); the updater is then simply skipped,
/// never a reason to refuse to play.
pub fn currentExecutable(io: std.Io, buffer: *[std.Io.Dir.max_path_bytes]u8) ?Program {
    const length = std.process.executablePath(io, buffer) catch return null;
    return .at(buffer[0..length]);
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
fn startUpdateCheck(home: package.update.Home, config: *const package.launch.Config) void {
    const allocator = std.heap.page_allocator;
    const job = (package.update.LaunchCheck.init(allocator, home, config) catch return) orelse return;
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
    const outcome = package.update.runForLaunch(init.gpa, init.io, fetcher.fetcher(), .{ .exe_dir = dir }, config);
    try out.print("{s}\n", .{outcome.describe()});
    return exit_ok;
}

test {
    _ = @import("launched_game_tests.zig");
}
