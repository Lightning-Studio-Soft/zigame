//! **zigame's own update at the edges of an editor session**
//! (docs/PACKAGING.md → "zigame updates itself").
//!
//! `zigame`'s editor command calls `Edge.begin` before the window opens and
//! `Edge.end` after it closed. Between the two the editor holds a shared lock
//! on the install's `in-use.lock`, so a swap never happens while any editor of
//! the install runs. Whoever changes who holds it takes `gate.lock` first, so
//! an editor's start never finds it between two owners and never runs
//! without it:
//!
//! - **begin**: alone (the lock taken exclusively), finish or put back a swap a
//!   crash cut short, put a waiting update in place and start the new program
//!   instead (`relaunch`, which counts that start first), or hand an MSI
//!   install's update to the helper. A version on trial counts this start; the
//!   third start of one that never lasted goes back by itself. Then it keeps
//!   the lock shared, and marks itself open in `editors/` (`othersOpen`
//!   reads the marks and never lets go of the lock to look).
//! - **end**: a clean close ends the trial; **Update and restart** (`restart`)
//!   lets go of the lock, puts the update in place and starts the program
//!   again on the same project, and nothing else from the first command line
//!   (a `--say` turn is never sent twice).
//!
//! The editor reads `Edge.current` to offer the update; a test editor has none.
const std = @import("std");
const builtin = @import("builtin");
const engine = @import("update_engine.zig");
const swap = @import("update_engine_swap.zig");
const msi = @import("update_engine_msi.zig");
const window = @import("update_engine_window.zig");
const handover = @import("update_engine_handover.zig");
const update = @import("update.zig");
const engine_release = @import("engine_release.zig");
const version_mod = @import("../version.zig");
const child_run = @import("../util/child_run.zig");

const Allocator = std.mem.Allocator;
const Install = engine.Install;
const log = @import("../util/log.zig").scoped(.update);

/// Set by the editor's **Update and restart** (and Go back): `end` acts on it.
pub const restart = struct {
    var requested: std.atomic.Value(bool) = .init(false);

    pub fn request() void {
        requested.store(true, .release);
    }

    pub fn isRequested() bool {
        return requested.load(.acquire);
    }

    /// No restart asked for (a test's starting point).
    pub fn clear() void {
        requested.store(false, .release);
    }
};

/// What `begin` decided.
pub const Before = enum {
    /// Open the editor.
    run,
    /// A new program is in place (or the old one again): start it instead, and
    /// exit.
    relaunch,
    /// An MSI install's helper was started: exit so it can install.
    handoff,
};

pub const Edge = struct {
    allocator: Allocator,
    io: std.Io,
    /// This copy's install, or why it has none.
    found: engine.Found,
    /// The shared in-use lock held while the editor runs.
    lock: ?std.Io.File = null,
    /// This editor's mark in `editors/`, held exclusively while it runs.
    mark: ?std.Io.File = null,
    mark_name: [mark_name_len]u8 = undefined,
    /// What the editor says once at start: an update put in place, or a
    /// version that went back by itself.
    started: swap.Result = .{ .outcome = .nothing },
    /// When the window opened (monotonic seconds); a start that lasts
    /// `swap.trial_seconds` ends the version's trial (`confirmIfLasted`).
    opened_at: ?i64 = null,
    /// The trial was ended in this run.
    confirmed: bool = false,
    /// The version this program is.
    current_version: []const u8 = version_mod.engine,
    /// The key a staged list must be signed with.
    public_key: []const u8 = engine.public_key,
    /// macOS: what an app must pass before it is swapped in; null is the real
    /// `codesign` and Gatekeeper.
    app_check: ?engine.AppCheck = null,
    /// The swap that started this program counted this start already
    /// (`engine.launch_env`).
    launch_counted: bool = false,
    /// The project the editor has open: what **Update and restart** opens
    /// again (nothing else of the command line).
    project_dir: ?[]const u8 = null,
    /// The process's environment, which a program started again inherits;
    /// null in a test.
    environ: ?*const std.process.Environ.Map = null,
    /// The updater window's door; null is `window.current` (none in a test).
    door: ?window.Door = null,
    /// The updater window shows (a swap, a Go back, a start being waited for).
    window_open: bool = false,
    /// The ticket of the updater window that started this program
    /// (`handover.env_name`): taken at `begin`, given back after the first
    /// frame (`noteShown`), passed on when this start starts another.
    shown_token: ?handover.Token = null,
    taken: ?handover.Taken = null,

    /// The editor's copy, while it runs; null in a test editor.
    pub var current: ?*Edge = null;

    pub fn install(self: *Edge) ?*const Install {
        return switch (self.found) {
            .install => |*found| found,
            .none => null,
        };
    }

    /// Detect this copy and do what waits before the window opens.
    pub fn begin(self: *Edge) Before {
        const install_ptr = self.install() orelse return .run;
        const io = self.io;
        const allocator = self.allocator;
        // A swap under way holds the gate: wait for it rather than open
        // without the in-use lock.
        var gate = engine.waitLock(allocator, io, install_ptr.work, engine.gate_lock_name, .exclusive) catch |err| {
            log.warn("the update's work folder is not usable ({s}): this start does not update", .{@errorName(err)});
            self.opened_at = monotonicSeconds(io);
            return .run;
        };
        defer gate.close(io);
        if (self.alone(install_ptr)) |before| return before;
        // Under the gate no one holds the lock exclusively: from here every
        // editor of the install shares it.
        self.lock = engine.waitLock(allocator, io, install_ptr.work, engine.in_use_lock_name, .shared) catch null;
        if (self.lock != null) self.markOpen(install_ptr);
        self.opened_at = monotonicSeconds(io);
        // The window opens: the updater window that started this program
        // waits for its first frame (`noteShown`).
        if (self.shown_token) |*token| self.taken = handover.Taken.take(allocator, io, install_ptr, token);
        return .run;
    }

    /// **The editor's first frame is on the screen**: the updater window
    /// that started it closes (`update_engine_handover.zig`).
    pub fn noteShown(self: *Edge) void {
        if (self.taken) |*held| held.shown(self.allocator, self.io);
        self.taken = null;
    }

    /// `noteShown` on the editor's edge, from its frame loop (after the
    /// present); nothing once done, or with no edge.
    pub fn noteFrameShown() void {
        if (current) |open| if (open.taken != null) open.noteShown();
    }

    fn doorOf(self: *const Edge) ?window.Door {
        return self.door orelse window.current;
    }

    fn openWindow(self: *Edge, opening: window.Opening) void {
        const door = self.doorOf() orelse return;
        self.window_open = door.open(opening);
    }

    fn closeWindow(self: *Edge) void {
        if (!self.window_open) return;
        self.window_open = false;
        if (self.doorOf()) |door| door.close();
    }

    /// Open the updater window for what waits: an update going in, or a Go
    /// back. An MSI install's waits for Windows Installer's helper, whose
    /// own window shows it (`finishMsi`).
    fn openForPending(self: *Edge, install_ptr: *const Install) void {
        if (install_ptr.kind == .windows_msi) return;
        const parsed = engine.readMarker(engine.Pending, self.allocator, self.io, install_ptr, engine.pending_name) orelse return;
        defer parsed.deinit();
        const pending = parsed.value;
        if (!engine_release.validVersion(pending.version)) return;
        self.openWindow(.{
            .job = if (!pending.back) .update else if (pending.automatic) .went_back_by_itself else .go_back,
            .kind = install_ptr.kind,
            .from = .of(self.current_version),
            .to = .of(pending.version),
        });
    }

    /// The version kept for Go back ("" when none).
    fn keptVersion(self: *Edge, install_ptr: *const Install) engine_release.Version {
        return swap.readStatus(self.allocator, self.io, install_ptr).previous;
    }

    /// The swap (`applyPending`, or the return after failed starts), on the
    /// window's worker while it draws the steps when it shows.
    fn runSwap(self: *Edge, options: swap.Options, after_failed_starts: bool) swap.Result {
        if (self.window_open) if (self.doorOf()) |door| {
            var job: SwapJob = .{ .options = options, .after_failed_starts = after_failed_starts };
            door.run(job.work());
            return job.result;
        };
        return if (after_failed_starts) swap.goBackAfterFailedStarts(options) else swap.applyPending(options);
    }

    /// With the window showing: **Go back** after a failure, asked for and
    /// put in place, the window showing it. Null when there is nothing to go
    /// back to, or the person closed the window instead.
    fn goBackShown(self: *Edge, install_ptr: *const Install, from: []const u8, lock_held: bool) ?swap.Result {
        const door = self.doorOf() orelse return null;
        while (true) {
            const previous = (swap.requestGoBack(self.allocator, self.io, install_ptr) catch null) orelse return null;
            self.window_open = door.open(.{ .job = .go_back, .kind = install_ptr.kind, .from = .of(from), .to = previous });
            const back = self.runSwap(self.swapOptions(install_ptr, from, lock_held), false);
            if (back.outcome == .went_back) return back;
            if (!self.window_open) return null;
            if (door.fail(.{ .swap = back.outcome }, self.keptVersion(install_ptr)) == .close) return null;
        }
    }

    fn swapOptions(self: *Edge, install_ptr: *const Install, current_version: []const u8, lock_held: bool) swap.Options {
        return .{
            .allocator = self.allocator,
            .io = self.io,
            .install = install_ptr,
            .current_version = current_version,
            .lock_held = lock_held,
            .public_key = self.public_key,
            .app_check = self.app_check,
        };
    }

    /// Under the gate: drop the marks of editors that ended without
    /// removing theirs, and add this one's.
    fn markOpen(self: *Edge, install_ptr: *const Install) void {
        const io = self.io;
        const allocator = self.allocator;
        const folder = install_ptr.workPath(allocator, engine.editors_dir_name) catch return;
        defer allocator.free(folder);
        engine.ensurePrivate(io, folder) catch return;
        if (std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true })) |opened| {
            var dir = opened;
            defer dir.close(io);
            var entries = dir.iterate();
            while (entries.next(io) catch null) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, mark_suffix)) continue;
                var stale = (engine.takeLock(allocator, io, folder, entry.name, .exclusive) catch continue) orelse continue;
                stale.close(io);
                dir.deleteFile(io, entry.name) catch {};
            }
        } else |_| {}
        var random: [mark_random_bytes]u8 = undefined;
        io.random(&random);
        _ = std.fmt.bufPrint(&self.mark_name, "{s}" ++ mark_suffix, .{std.fmt.bytesToHex(random, .lower)}) catch return;
        self.mark = engine.waitLock(allocator, io, folder, &self.mark_name, .exclusive) catch null;
    }

    /// `begin`'s part with the in-use lock exclusively, when no other editor
    /// holds it: what waits, and the trial. Non-null: start another program
    /// instead of opening the window.
    fn alone(self: *Edge, install_ptr: *const Install) ?Before {
        const io = self.io;
        const allocator = self.allocator;
        var exclusive = (engine.takeLock(allocator, io, install_ptr.work, engine.in_use_lock_name, .exclusive) catch null) orelse return null;
        defer exclusive.close(io);
        const options = self.swapOptions(install_ptr, self.current_version, true);
        // The updater window shows what waits (and stays, on a relaunch,
        // until the new program's window is up).
        self.openForPending(install_ptr);
        const applied = self.runSwap(options, false);
        self.started = applied;
        if (self.afterStartSwap(install_ptr, applied)) |before| return before;
        switch (swap.noteStart(allocator, io, install_ptr, self.current_version, self.launch_counted)) {
            .normal, .on_trial => {},
            .go_back => {
                if (install_ptr.kind != .windows_msi) self.openWindow(.{
                    .job = .went_back_by_itself,
                    .kind = install_ptr.kind,
                    .from = .of(self.current_version),
                    .to = self.keptVersion(install_ptr),
                });
                const back = self.runSwap(options, true);
                self.started = back;
                if (self.afterStartSwap(install_ptr, back)) |before| return before;
            },
        }
        return null;
    }

    /// What a swap at start leads to: start the program put in place, hand
    /// an MSI install's update over, or (on a failure the window shows, and
    /// the person's Go back) go back and start that. Null: open this editor.
    fn afterStartSwap(self: *Edge, install_ptr: *const Install, applied: swap.Result) ?Before {
        switch (applied.outcome) {
            // The window stays until the program started shows its own.
            .swapped, .went_back => return .relaunch,
            // The helper waits for this lock, let go when this process exits.
            .msi_handoff => {
                self.closeWindow();
                if (handOverMsi(self.allocator, self.io, install_ptr, true, self.project_dir)) return .handoff;
                return null;
            },
            .nothing => {
                self.closeWindow();
                return null;
            },
            else => {},
        }
        if (!self.window_open) return null;
        const door = self.doorOf().?;
        // The version that was in place still is: Close opens it.
        if (door.fail(.{ .swap = applied.outcome }, self.keptVersion(install_ptr)) == .go_back) {
            if (self.goBackShown(install_ptr, self.current_version, true)) |back| {
                self.started = back;
                return .relaunch;
            }
        }
        self.closeWindow();
        return null;
    }

    /// Once a frame: a start that lasted `swap.trial_seconds` ends the
    /// version's trial (a crash after that is not the update's).
    pub fn confirmIfLasted(self: *Edge) void {
        if (self.confirmed) return;
        const opened = self.opened_at orelse return;
        if (monotonicSeconds(self.io) - opened < swap.trial_seconds) return;
        self.confirmed = true;
        const install_ptr = self.install() orelse return;
        swap.confirmStart(self.allocator, self.io, install_ptr, self.current_version);
    }

    /// Another editor of this install is open (the swap would wait for it):
    /// another editor's mark in `editors/` is held. This editor's own in-use
    /// lock is never let go to look.
    pub fn othersOpen(self: *Edge) bool {
        const install_ptr = self.install() orelse return false;
        const io = self.io;
        const allocator = self.allocator;
        const folder = install_ptr.workPath(allocator, engine.editors_dir_name) catch return true;
        defer allocator.free(folder);
        var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return false;
        defer dir.close(io);
        var entries = dir.iterate();
        while (entries.next(io) catch return true) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, mark_suffix)) continue;
            if (self.mark != null and std.mem.eql(u8, entry.name, &self.mark_name)) continue;
            var probe = (engine.takeLock(allocator, io, folder, entry.name, .exclusive) catch return true) orelse return true;
            probe.close(io);
        }
        return false;
    }

    /// Let go of the in-use lock and remove this editor's mark. A ticket
    /// still held is let go unshown: the window that waits says so.
    pub fn close(self: *Edge) void {
        if (self.taken) |*held| held.release(self.allocator, self.io);
        self.taken = null;
        if (self.lock) |*held| held.close(self.io);
        self.lock = null;
        const mark = if (self.mark) |*held| held else return;
        mark.close(self.io);
        self.mark = null;
        const install_ptr = self.install() orelse return;
        const folder = install_ptr.workPath(self.allocator, engine.editors_dir_name) catch return;
        defer self.allocator.free(folder);
        var dir = std.Io.Dir.cwd().openDir(self.io, folder, .{}) catch return;
        defer dir.close(self.io);
        dir.deleteFile(self.io, &self.mark_name) catch {};
    }

    /// After the window closed: end the trial, and on **Update and restart**
    /// put the update in place and start again, on the project that was open
    /// and nothing else. Returns true when a new program was started (or a
    /// helper took over). The updater window shows it, from the swap until
    /// the new program's window is up.
    pub fn end(self: *Edge) bool {
        const install_ptr = self.install() orelse return false;
        swap.confirmStart(self.allocator, self.io, install_ptr, self.current_version);
        if (!restart.isRequested()) return false;
        self.close();
        self.openForPending(install_ptr);
        const applied = self.runSwap(self.swapOptions(install_ptr, self.current_version, false), false);
        log.info("Update and restart: {s}", .{applied.outcome.describe()});
        if (applied.outcome == .msi_handoff) {
            self.closeWindow();
            return handOverMsi(self.allocator, self.io, install_ptr, true, self.project_dir);
        }
        var argv_buffer: [2][]const u8 = .{ install_ptr.launch, self.project_dir orelse "" };
        const argv = if (self.project_dir != null) argv_buffer[0..2] else argv_buffer[0..1];
        switch (applied.outcome) {
            .swapped, .went_back => return self.startWatched(install_ptr, argv, applied.version.slice()),
            .nothing => {},
            else => if (self.window_open) {
                // The version that was in place still is: Close opens it.
                if (self.doorOf().?.fail(.{ .swap = applied.outcome }, self.keptVersion(install_ptr)) == .go_back) {
                    if (self.goBackShown(install_ptr, self.current_version, false)) |back| {
                        return self.startWatched(install_ptr, argv, back.version.slice());
                    }
                }
            },
        }
        // Whatever happened, the person asked for zigame back.
        self.closeWindow();
        return self.startCounted(install_ptr, argv, "", null);
    }

    /// Start the program `begin` put in place (or back) instead of opening
    /// the window, with this command line: nothing in it has acted yet.
    pub fn relaunch(self: *Edge, own_args: []const []const u8) bool {
        const install_ptr = self.install() orelse return false;
        return self.startWatched(install_ptr, own_args, self.started.version.slice());
    }

    /// Start `version`, just put in place. With the updater window showing,
    /// it stays until that program's window is up; one that never shows is
    /// told in the window, whose **Go back** puts the kept version back and
    /// starts that. Without one, a window that started this program keeps
    /// waiting for the program this one starts (its ticket is passed on).
    fn startWatched(self: *Edge, install_ptr: *const Install, argv: []const []const u8, version: []const u8) bool {
        const door = (if (self.window_open) self.doorOf() else null) orelse {
            const passed: ?*const handover.Token = if (self.shown_token) |*token| token else null;
            return self.startCounted(install_ptr, argv, version, passed);
        };
        var in_place: engine_release.Version = .of(version);
        while (true) {
            door.step(.start);
            var ticket = handover.Ticket.create(self.allocator, self.io, install_ptr) catch |err| {
                log.warn("the updater window cannot wait for the new window ({s}): it closes now", .{@errorName(err)});
                self.closeWindow();
                return self.startCounted(install_ptr, argv, in_place.slice(), null);
            };
            const started = self.startCounted(install_ptr, argv, in_place.slice(), &ticket.token);
            const kept = self.keptVersion(install_ptr);
            const choice: window.Choice = if (!started) door.fail(.not_started, kept) else switch (door.handOver(&ticket, kept)) {
                .shown => {
                    ticket.deinit(self.allocator, self.io);
                    self.window_open = false;
                    return true;
                },
                .chose => |chosen| chosen,
            };
            ticket.deinit(self.allocator, self.io);
            if (choice == .close) break;
            const back = self.goBackShown(install_ptr, in_place.slice(), false) orelse break;
            in_place = back.version;
        }
        self.closeWindow();
        return true;
    }

    /// Count the start of `version` (when one is on trial) and start it,
    /// handing it the updater window's ticket when one waits for it.
    fn startCounted(self: *Edge, install_ptr: *const Install, argv: []const []const u8, version: []const u8, ticket: ?*const handover.Token) bool {
        if (version.len > 0) swap.countLaunch(self.allocator, self.io, install_ptr, version);
        return startProgram(.{
            .allocator = self.allocator,
            .io = self.io,
            .program = install_ptr.launch,
            .argv = argv,
            .launch_version = version,
            .environ = self.environ,
            .shown_token = ticket,
        });
    }

    pub fn deinit(self: *Edge) void {
        self.closeWindow();
        self.close();
        self.found.deinit(self.allocator);
        if (current == self) current = null;
        self.* = undefined;
    }
};

/// The swap on the updater window's worker: its own `Io`, and the window
/// told each step.
const SwapJob = struct {
    options: swap.Options,
    after_failed_starts: bool,
    result: swap.Result = .{ .outcome = .failed },

    fn work(self: *SwapJob) window.Work {
        return .{ .context = self, .run_fn = runJob };
    }

    fn runJob(context: *anyopaque, io: std.Io, progress: window.Progress) void {
        const self: *SwapJob = @ptrCast(@alignCast(context));
        var options = self.options;
        options.io = io;
        options.progress = progress;
        self.result = if (self.after_failed_starts) swap.goBackAfterFailedStarts(options) else swap.applyPending(options);
    }
};

const mark_suffix = ".lock";
const mark_random_bytes = 8;
const mark_name_len = mark_random_bytes * 2 + mark_suffix.len;

/// The editor command's edge: detect this copy (from the running program and
/// the environment).
pub fn edge(allocator: Allocator, io: std.Io, environ: *const std.process.Environ.Map) Edge {
    const found = engine.detectSelf(allocator, io, .ofProcess(environ)) catch Found{ .none = .other_layout };
    const counted = environ.get(engine.launch_env) orelse "";
    return .{
        .allocator = allocator,
        .io = io,
        .found = found,
        .environ = environ,
        .launch_counted = std.mem.eql(u8, counted, version_mod.engine),
        .shown_token = handover.parseToken(environ.get(handover.env_name) orelse ""),
    };
}

const Found = engine.Found;

fn monotonicSeconds(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toSeconds();
}

/// Copy this program to the helper's place and start it on the install
/// (`update finish-msi`); it waits for this process to exit.
fn handOverMsi(allocator: Allocator, io: std.Io, install: *const Install, start_after: bool, project_dir: ?[]const u8) bool {
    if (builtin.is_test) return false; // a test never starts a program
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = std.process.executablePath(io, &buffer) catch return false;
    const helper = msi.placeHelper(allocator, io, install, buffer[0..length]) catch |err| {
        log.err("the update helper could not be placed: {s}", .{@errorName(err)});
        return false;
    };
    defer allocator.free(helper);
    var argv: [6][]const u8 = undefined;
    return spawnDetached(.{ .allocator = allocator, .io = io, .program = helper, .argv = msi.helperArgv(&argv, helper, install, start_after, project_dir) });
}

/// What `startProgram` starts.
pub const Start = struct {
    allocator: Allocator,
    io: std.Io,
    /// Absolute.
    program: []const u8,
    /// The command line: its first item stands for the program.
    argv: []const []const u8,
    /// The version whose start the caller counted (`swap.countLaunch`); ""
    /// for none.
    launch_version: []const u8 = "",
    /// The environment the program inherits; null is this process's own.
    environ: ?*const std.process.Environ.Map = null,
    /// The updater window's ticket, handed over (`handover.env_name`); null
    /// for none.
    shown_token: ?*const handover.Token = null,
};

/// Start `program` with the rest of `argv` (past its first item), not
/// waiting for it.
pub fn startProgram(start: Start) bool {
    if (!std.fs.path.isAbsolute(start.program)) return false;
    const all = start.allocator.alloc([]const u8, @max(start.argv.len, 1)) catch return false;
    defer start.allocator.free(all);
    all[0] = start.program;
    if (start.argv.len > 1) @memcpy(all[1..], start.argv[1..]);
    var spawn = start;
    spawn.argv = all;
    return spawnDetached(spawn);
}

/// A test's record of the programs it would have started.
pub const Recorder = struct {
    count: usize = 0,
    text: [2048]u8 = undefined,
    len: usize = 0,
    version: [32]u8 = undefined,
    version_len: usize = 0,
    /// The updater window's ticket the last start was handed, if any.
    token: ?handover.Token = null,

    /// The last command line, one item a line.
    pub fn argv(self: *const Recorder) []const u8 {
        return self.text[0..self.len];
    }

    /// The version the last start counted already ("" for none).
    pub fn launchVersion(self: *const Recorder) []const u8 {
        return self.version[0..self.version_len];
    }

    fn record(self: *Recorder, all: []const []const u8, launch_version: []const u8) void {
        self.count += 1;
        var writer: std.Io.Writer = .fixed(&self.text);
        for (all, 0..) |arg, index| {
            if (index > 0) writer.writeByte('\n') catch {};
            writer.writeAll(arg) catch {};
        }
        self.len = writer.end;
        const length = @min(launch_version.len, self.version.len);
        @memcpy(self.version[0..length], launch_version[0..length]);
        self.version_len = length;
    }
};

/// A test's recorder; a test never starts a program.
pub var recorder: ?*Recorder = null;

fn spawnDetached(start: Start) bool {
    if (builtin.is_test) {
        if (recorder) |into| {
            into.record(start.argv, start.launch_version);
            into.token = if (start.shown_token) |token| token.* else null;
        }
        // A start a test records stands for one that began.
        return recorder != null;
    }
    // The program started says whether its start is counted already, and
    // never passes on what this process was told.
    var environ: ?std.process.Environ.Map = null;
    defer if (environ) |*map| map.deinit();
    if (start.environ) |inherited| {
        environ = inherited.clone(start.allocator) catch null;
        if (environ) |*map| {
            if (start.launch_version.len > 0) {
                map.put(engine.launch_env, start.launch_version) catch {};
            } else {
                _ = map.swapRemove(engine.launch_env);
            }
            if (start.shown_token) |token| {
                map.put(handover.env_name, token) catch {};
            } else {
                _ = map.swapRemove(handover.env_name);
            }
        }
    }
    _ = child_run.start(start.io, .{
        .argv = start.argv,
        .environ_map = if (environ) |*map| map else null,
        .create_no_window = builtin.os.tag == .windows,
    }) catch |err| {
        log.err("{s} could not be started: {s}", .{ start.argv[0], @errorName(err) });
        return false;
    };
    return true;
}

// ─── The command line's doors ────────────────────────────────────────────────

/// What `zigame update apply` and `rollback` need: the copy they run from,
/// the network (a fake in a test) and, for a test, the key and the list.
pub const CommandOptions = struct {
    allocator: Allocator,
    io: std.Io,
    found: *const Found,
    fetcher: ?update.Fetcher = null,
    public_key: []const u8 = engine.public_key,
    manifest_url: []const u8 = engine.latest_manifest_url,
    current_version: []const u8 = version_mod.engine,
    /// macOS: what a staged app must pass; null is `AppCheck.system`.
    app_check: ?engine.AppCheck = null,
};

/// `zigame update apply`: download, check and stage the newest zigame for
/// this install, and put it in place now when no editor of the install is
/// open (else at the next start). True when it ended well (newest already
/// is fine). The words go to `out`.
pub fn applyCommand(options: CommandOptions, out: *std.Io.Writer) !bool {
    const install = switch (options.found.*) {
        .install => |*found| found,
        .none => |why| {
            try out.print("zigame {s}: {s}. The newest is on {s}\n", .{ options.current_version, why.describe(), engine_release.latest_page });
            return false;
        },
    };
    const fetcher = options.fetcher orelse return error.NoNetwork;
    // The person asked: even the version gone back from is installed.
    const staged = engine.stage(.{
        .allocator = options.allocator,
        .io = options.io,
        .fetcher = fetcher,
        .install = install,
        .public_key = options.public_key,
        .current_version = options.current_version,
        .manifest_url = options.manifest_url,
        .app_check = options.app_check,
    });
    switch (staged.outcome) {
        .staged => {},
        .up_to_date => {
            try out.print("zigame {s} is the newest.\n", .{options.current_version});
            return true;
        },
        else => {
            try out.print("zigame was not updated: {s}.\n", .{staged.outcome.describe()});
            return false;
        },
    }
    try out.print("zigame {s} is downloaded and checked.\n", .{staged.version.slice()});
    return putInPlace(options, install, out);
}

/// `zigame update rollback`: put back the version the last update replaced
/// (kept on disk; nothing downloads).
pub fn rollbackCommand(options: CommandOptions, out: *std.Io.Writer) !bool {
    const install = switch (options.found.*) {
        .install => |*found| found,
        .none => |why| {
            try out.print("zigame {s}: {s}.\n", .{ options.current_version, why.describe() });
            return false;
        },
    };
    const previous = try swap.requestGoBack(options.allocator, options.io, install) orelse {
        try out.writeAll("No earlier zigame is kept here: Go back needs an update made by this zigame first.\n");
        return false;
    };
    try out.print("Going back to zigame {s}.\n", .{previous.slice()});
    return putInPlace(options, install, out);
}

/// The swap, now, when no editor of the install is open.
fn putInPlace(options: CommandOptions, install: *const Install, out: *std.Io.Writer) !bool {
    var locks = (swap.takeSwapLocks(options.allocator, options.io, install) catch null) orelse {
        try out.writeAll("A zigame editor of this install is open: it goes in when the editor starts next (or use Update and restart in it).\n");
        return true;
    };
    // An MSI install's helper waits for these locks: let go before it starts.
    var held = true;
    defer if (held) locks.release(options.io);
    const applied = swap.applyPending(.{
        .allocator = options.allocator,
        .io = options.io,
        .install = install,
        .current_version = options.current_version,
        .lock_held = true,
        .public_key = options.public_key,
        .app_check = options.app_check,
    });
    switch (applied.outcome) {
        .swapped, .went_back => {
            try out.print("zigame {s} is in place; zigame {s} is kept (`zigame update rollback` goes back to it).\n", .{ applied.version.slice(), applied.from.slice() });
            return true;
        },
        .msi_handoff => {
            locks.release(options.io);
            held = false;
            if (!handOverMsi(options.allocator, options.io, install, false, null)) {
                try out.writeAll("Windows Installer could not be started for the update; it is tried again at the editor's next start.\n");
                return false;
            }
            try out.writeAll("Windows Installer puts it in place once this command has exited (a minute at most).\n");
            return true;
        },
        else => {
            try out.print("It was not put in place: {s}.\n", .{applied.outcome.describe()});
            return false;
        },
    }
}

/// The real network for one update: the editor's own budget and user agent.
pub fn httpFetcher(http: *update.HttpFetcher, allocator: Allocator, io: std.Io) update.Fetcher {
    http.* = .{ .allocator = allocator, .io = io, .budget_ms = engine.budget_ms, .user_agent = engine.user_agent };
    return http.fetcher();
}

/// What `zigame update finish-msi` was given.
pub const FinishCommand = struct {
    allocator: Allocator,
    io: std.Io,
    /// The install folder.
    folder: []const u8,
    /// Start zigame again once done (an editor handed over).
    start_after: bool,
    /// The project that editor had open, opened again.
    project_dir: ?[]const u8 = null,
    environ: *const std.process.Environ.Map,
    /// Tests: a fake msiexec.
    runner: msi.Runner = msi.Runner.system,
    /// The key the kept list must be signed with.
    public_key: []const u8 = engine.public_key,
    /// Tests: give up waiting for the editors at once.
    wait_ms: u64 = msi.wait_ms,
    /// The updater window; null is `window.current` (none in a test).
    door: ?window.Door = null,
};

/// `zigame update finish-msi <folder> [start [<project>]]`: the helper's
/// whole run. The updater window shows it (waiting for the editors to close,
/// the check, Windows Installer) and, when zigame starts again, stays until
/// its window is up.
pub fn finishMsi(command: FinishCommand) msi.Outcome {
    const allocator = command.allocator;
    const io = command.io;
    const program = std.fs.path.join(allocator, &.{ command.folder, "zigame.exe" }) catch return .failed;
    defer allocator.free(program);
    var found = engine.detect(allocator, io, .windows, program, .ofProcess(command.environ)) catch return .failed;
    defer found.deinit(allocator);
    const install_ptr = switch (found) {
        .install => |*found_install| found_install,
        .none => return .nothing,
    };
    if (install_ptr.kind != .windows_msi) return .nothing;
    const door = command.door orelse window.current;
    var shown = false;
    if (door) |opened| if (engine.readMarker(engine.Pending, allocator, io, install_ptr, engine.pending_name)) |parsed| {
        defer parsed.deinit();
        if (engine_release.validVersion(parsed.value.version)) shown = opened.open(.{
            .job = if (parsed.value.back) .go_back else .msi_update,
            .kind = .windows_msi,
            .from = .of(version_mod.engine),
            .to = .of(parsed.value.version),
        });
    };
    var job: MsiJob = .{ .options = .{
        .allocator = allocator,
        .io = io,
        .install = install_ptr,
        .runner = command.runner,
        .public_key = command.public_key,
        .wait_ms = command.wait_ms,
    } };
    if (shown) door.?.run(job.work()) else job.outcome = msi.finish(job.options);
    const outcome = job.outcome;
    if (shown) switch (outcome) {
        .installed => {},
        .nothing => {
            door.?.close();
            shown = false;
        },
        // What was installed still is; Close goes on (and starts it again).
        .still_open, .refused, .failed => _ = door.?.fail(.{ .swap = switch (outcome) {
            .still_open => .msi_gave_up,
            .refused => .refused,
            else => .failed,
        } }, .{}),
    };
    if (shown and (outcome != .installed or !command.start_after)) {
        door.?.close();
        shown = false;
    }
    if (command.start_after) {
        // The version just installed is on trial: its start is counted here.
        var on_trial: engine_release.Version = .{};
        if (outcome == .installed) if (engine.readMarker(engine.Trial, allocator, io, install_ptr, engine.trial_name)) |trial| {
            defer trial.deinit();
            if (engine_release.validVersion(trial.value.version)) on_trial = .of(trial.value.version);
        };
        if (on_trial.slice().len > 0) swap.countLaunch(allocator, io, install_ptr, on_trial.slice());
        var argv_buffer: [2][]const u8 = .{ install_ptr.launch, command.project_dir orelse "" };
        const argv = if (command.project_dir != null) argv_buffer[0..2] else argv_buffer[0..1];
        var start: Start = .{
            .allocator = allocator,
            .io = io,
            .program = install_ptr.launch,
            .argv = argv,
            .launch_version = on_trial.slice(),
            .environ = command.environ,
        };
        if (!shown) {
            _ = startProgram(start);
        } else {
            // The window stays until the new editor's is up; an MSI install
            // goes back through the editor (or `zigame update rollback`).
            door.?.step(.start);
            var ticket = handover.Ticket.create(allocator, io, install_ptr) catch null;
            defer if (ticket) |*made| made.deinit(allocator, io);
            if (ticket) |*made| start.shown_token = &made.token;
            const started = startProgram(start);
            if (!started) {
                _ = door.?.fail(.not_started, .{});
            } else if (ticket) |*made| switch (door.?.handOver(made, .{})) {
                .shown => shown = false,
                .chose => {},
            };
            if (shown) door.?.close();
        }
    }
    return outcome;
}

/// Windows Installer's part on the updater window's worker.
const MsiJob = struct {
    options: msi.FinishOptions,
    outcome: msi.Outcome = .failed,

    fn work(self: *MsiJob) window.Work {
        return .{ .context = self, .run_fn = runJob };
    }

    fn runJob(context: *anyopaque, io: std.Io, progress: window.Progress) void {
        const self: *MsiJob = @ptrCast(@alignCast(context));
        var options = self.options;
        options.io = io;
        options.progress = progress;
        self.outcome = msi.finish(options);
    }
};

test {
    _ = @import("update_engine_run_tests.zig");
}
