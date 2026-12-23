//! **An MSI install updates through Windows Installer** (docs/PACKAGING.md →
//! "zigame updates itself", "The MSI").
//!
//! The per-user MSI is a product Windows knows: Apps & features lists its
//! version, and a repair puts its own files back. Swapping its files in place
//! would leave the list on the old version and let a repair undo the update,
//! so an MSI install runs the new `.msi` quietly instead, as a major upgrade
//! of itself (no admin prompt: the package installs per user).
//!
//! Windows Installer cannot replace a program that is running, so the editor
//! hands over to a helper: a copy of itself in the work folder, started with
//! `zigame update finish-msi <install folder>`, which waits until every
//! editor of the install has closed (the in-use lock, under the gate),
//! believes the `.msi` again (its kept list's signature and digest, or the
//! kept folder's digest going back), runs `<system folder>\msiexec.exe /i <msi>
//! /qn /norestart /l*v <log>` (the folder Windows names, never a variable's),
//! keeps the `.msi` it installed for **Go back**, and starts zigame again on
//! the project that was open. Going back installs the kept older `.msi` the
//! same way (the package allows downgrades). A test never runs msiexec: it
//! hands in a `Runner`.
const std = @import("std");
const builtin = @import("builtin");
const engine = @import("update_engine.zig");
const update = @import("update.zig");
const window = @import("update_engine_window.zig");
const engine_release = @import("engine_release.zig");
const child_run = @import("../util/child_run.zig");
const copy_file = @import("../util/copy_file.zig");
const swap_locks = @import("update_engine_swap.zig");
const version_mod = @import("../version.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Install = engine.Install;
const Version = engine_release.Version;
const log = @import("../util/log.zig").scoped(.update);

/// The helper's own file name in the work folder.
pub const helper_name = "zigame-update-helper.exe";
/// The folder holding the `.msi` installed now (by this updater).
pub const installed_dir_name = "installed";
/// msiexec's log of the last run.
pub const log_name = "msiexec.log";
/// What the last run concluded, for the editor to say.
pub const result_name = "msi_result.json";
/// How long the helper waits for the editors to close.
pub const wait_ms: u64 = 120 * 1000;
const poll_ms: u64 = 250;

/// msiexec's exit codes that mean installed: done, and done but Windows
/// finishes replacing a file in use at its next restart.
pub const success_codes = [_]u32{ 0, 3010 };

/// Runs msiexec (or, in a test, says what it would have done).
pub const Runner = struct {
    context: ?*anyopaque = null,
    run: *const fn (context: ?*anyopaque, allocator: Allocator, io: std.Io, argv: []const []const u8) anyerror!u32,

    /// The real one: wait for msiexec and return its exit code.
    pub const system: Runner = .{ .run = runSystem };
};

fn runSystem(_: ?*anyopaque, allocator: Allocator, io: std.Io, argv: []const []const u8) anyerror!u32 {
    if (builtin.os.tag != .windows) return error.NotWindows;
    const result = try child_run.runUnheld(allocator, io, .{
        .argv = argv,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .create_no_window = true,
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return switch (result.term) {
        .exited => |code| code,
        else => error.MsiexecDied,
    };
}

/// `<system folder>\msiexec.exe`, by its absolute path (never a bare program
/// name), the folder from `GetSystemDirectoryW`: not `%SystemRoot%`, which
/// whoever starts the process may set. Caller frees.
pub fn msiexecPath(allocator: Allocator) ![]u8 {
    if (builtin.os.tag != .windows) return allocator.dupe(u8, "C:\\Windows\\System32\\msiexec.exe");
    var wide: [260]u16 = undefined;
    const length = win32.GetSystemDirectoryW(&wide, wide.len);
    if (length == 0 or length >= wide.len) return error.NoSystemFolder;
    const folder = try std.unicode.wtf16LeToWtf8Alloc(allocator, wide[0..length]);
    defer allocator.free(folder);
    return std.fmt.allocPrint(allocator, "{s}\\msiexec.exe", .{std.mem.trimEnd(u8, folder, "\\")});
}

const win32 = struct {
    extern "kernel32" fn GetSystemDirectoryW(buffer: [*]u16, size: u32) callconv(.winapi) u32;
};

/// The quiet per-user install of `msi`: no window, no restart, a verbose log.
/// Every string is borrowed.
pub fn installArgv(buffer: *[7][]const u8, msiexec: []const u8, msi: []const u8, log_path: []const u8) []const []const u8 {
    buffer.* = .{ msiexec, "/i", msi, "/qn", "/norestart", "/l*v", log_path };
    return buffer;
}

/// What the helper did.
pub const Outcome = enum {
    /// The new version (or, going back, the older one) is installed.
    installed,
    /// Nothing waited.
    nothing,
    /// An editor of this install stayed open past `wait_ms`.
    still_open,
    /// The waiting `.msi` no longer matches its marker: deleted.
    refused,
    /// msiexec failed; the installed version is as it was.
    failed,
};

/// `<work>/msi_result.json`.
pub const ResultFile = struct {
    zigame_engine_msi: u32 = 0,
    outcome: []const u8 = "",
    version: []const u8 = "",
    exit_code: u32 = 0,
};

pub const FinishOptions = struct {
    allocator: Allocator,
    io: std.Io,
    install: *const Install,
    /// The version installed now (the helper is a copy of its program).
    current_version: []const u8 = version_mod.engine,
    runner: Runner = Runner.system,
    /// The key the kept list must be signed with.
    public_key: []const u8 = engine.public_key,
    /// Tests: give up waiting at once.
    wait_ms: u64 = wait_ms,
    /// The updater window: the steps as they are reached.
    progress: ?window.Progress = null,
};

/// **The helper's job**: wait for the editors to close, install what waits
/// with msiexec, keep the `.msi`s for Go back, and record the result. The
/// caller starts zigame again whatever happened.
pub fn finish(options: FinishOptions) Outcome {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    window.tell(options.progress, .wait_close);
    var locks = waitForEditors(options) orelse return record(options, .still_open, "", 0);
    defer locks.release(io);

    var parsed = engine.readMarker(engine.Pending, allocator, io, install, engine.pending_name) orelse return .nothing;
    defer parsed.deinit();
    const pending = parsed.value;
    const folder = (if (pending.back)
        install.workPath(allocator, engine.previous_dir_name)
    else
        std.fs.path.join(allocator, &.{ install.work, engine.staged_dir_name, pending.version })) catch return .failed;
    defer allocator.free(folder);
    const msi = install.stagedProgram(allocator, folder) catch return .failed;
    defer allocator.free(msi);
    window.tell(options.progress, if (pending.back) .check_kept else .verify);
    if (pending.zigame_engine_update != engine.format_version or !engine_release.validVersion(pending.version) or
        !std.mem.eql(u8, pending.kind, @tagName(Kind.windows_msi)) or !believed(options, pending, folder))
    {
        log.warn("the waiting .msi is no longer the one that was signed or kept", .{});
        engine.clearMarker(allocator, io, install, engine.pending_name);
        return record(options, .refused, pending.version, 0);
    }

    const msiexec = msiexecPath(allocator) catch return .failed;
    defer allocator.free(msiexec);
    const log_path = install.workPath(allocator, log_name) catch return .failed;
    defer allocator.free(log_path);
    var argv_buffer: [7][]const u8 = undefined;
    window.tell(options.progress, .msi_install);
    const code = options.runner.run(options.runner.context, allocator, io, installArgv(&argv_buffer, msiexec, msi, log_path)) catch |err| {
        log.err("msiexec could not run: {s}", .{@errorName(err)});
        engine.clearMarker(allocator, io, install, engine.pending_name);
        return record(options, .failed, pending.version, 0);
    };
    if (std.mem.indexOfScalar(u32, &success_codes, code) == null) {
        log.err("msiexec answered {d} installing zigame {s} (its log: {s})", .{ code, pending.version, log_path });
        engine.clearMarker(allocator, io, install, engine.pending_name);
        return record(options, .failed, pending.version, code);
    }
    keepPackages(options, pending) catch |err| log.warn("the installed .msi was not kept for Go back: {s}", .{@errorName(err)});
    return record(options, .installed, pending.version, code);
}

const Kind = engine.Kind;

/// The `.msi` is what was signed (forward: the kept list and the download's
/// digest) or what was kept (back: the kept folder's digest).
fn believed(options: FinishOptions, pending: engine.Pending, folder: []const u8) bool {
    const allocator = options.allocator;
    const io = options.io;
    if (!pending.back) {
        engine.verifyStaged(allocator, io, options.install, pending.version, options.public_key) catch return false;
        return true;
    }
    var kept = engine.previousVersion(allocator, io, options.install) orelse return false;
    defer kept.deinit();
    if (!std.mem.eql(u8, kept.value.version, pending.version)) return false;
    const tree = engine.treeDigest(allocator, io, folder) catch return false;
    return std.ascii.eqlIgnoreCase(&tree, kept.value.tree);
}

/// The installed program opens for writing: Windows refuses a running image
/// (the editor that handed over may still be exiting after it let go of its
/// lock), and msiexec /qn would otherwise leave the old program until a
/// restart of the computer.
fn programFree(options: FinishOptions) bool {
    const program = options.install.programIn(options.allocator, options.install.parent) catch return false;
    defer options.allocator.free(program);
    const file = std.Io.Dir.cwd().openFile(options.io, program, .{ .mode = .write_only }) catch |err| return err == error.FileNotFound;
    file.close(options.io);
    return true;
}

/// The swap's locks (the gate and the in-use lock), once every editor of the
/// install closed and no process runs the installed program; null after
/// `wait_ms`.
fn waitForEditors(options: FinishOptions) ?swap_locks.SwapLocks {
    var waited: u64 = 0;
    while (true) {
        if (swap_locks.takeSwapLocks(options.allocator, options.io, options.install) catch null) |taken| {
            var locks = taken;
            if (programFree(options)) return locks;
            locks.release(options.io);
        }
        if (waited >= options.wait_ms) return null;
        options.io.sleep(.fromMilliseconds(@intCast(poll_ms)), .awake) catch return null;
        waited += poll_ms;
    }
}

/// After an install: the `.msi` just installed becomes `installed/`, the one
/// before it `previous/` (with `previous.json`), so Go back can reinstall it.
fn keepPackages(options: FinishOptions, pending: engine.Pending) !void {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    const installed = try install.workPath(allocator, installed_dir_name);
    defer allocator.free(installed);
    const previous = try install.workPath(allocator, engine.previous_dir_name);
    defer allocator.free(previous);
    const outgoing = try install.workPath(allocator, "outgoing");
    defer allocator.free(outgoing);
    try Dir.cwd().deleteTree(io, outgoing);

    const had_installed = exists(io, installed);
    if (pending.back) {
        // previous/ was installed: the two trade places.
        if (had_installed) try Dir.cwd().rename(installed, Dir.cwd(), outgoing, io);
        try Dir.cwd().rename(previous, Dir.cwd(), installed, io);
        if (had_installed) try Dir.cwd().rename(outgoing, Dir.cwd(), previous, io);
    } else {
        const set = try std.fs.path.join(allocator, &.{ install.work, engine.staged_dir_name, pending.version });
        defer allocator.free(set);
        try Dir.cwd().deleteTree(io, previous);
        if (had_installed) try Dir.cwd().rename(installed, Dir.cwd(), previous, io);
        try Dir.cwd().rename(set, Dir.cwd(), installed, io);
        const staged = try install.workPath(allocator, engine.staged_dir_name);
        defer allocator.free(staged);
        Dir.cwd().deleteTree(io, staged) catch {};
    }
    engine.clearMarker(allocator, io, install, engine.pending_name);

    // previous.json names the version `previous/` holds, when it holds one
    // installed by this updater (a hand-installed .msi was never kept).
    const kept = try install.stagedProgram(allocator, previous);
    defer allocator.free(kept);
    if (had_installed and exists(io, kept)) {
        const tree = try engine.treeDigest(allocator, io, previous);
        try engine.writeMarker(allocator, io, install, engine.previous_name, engine.Previous{
            .zigame_engine_previous = engine.format_version,
            .version = options.current_version,
            .tree = &tree,
        });
    } else {
        engine.clearMarker(allocator, io, install, engine.previous_name);
    }
    if (pending.back) {
        // A Go back the person chose is remembered too (`update_engine_swap.commit`).
        try engine.writeMarker(allocator, io, install, engine.went_back_name, engine.WentBack{
            .zigame_engine_went_back = engine.format_version,
            .from = options.current_version,
            .to = pending.version,
            .shown = !pending.automatic,
            .manual = !pending.automatic,
        });
    } else {
        engine.clearMarker(allocator, io, install, engine.went_back_name);
    }
    if (pending.back and pending.automatic) {
        engine.clearMarker(allocator, io, install, engine.trial_name);
    } else {
        try engine.writeMarker(allocator, io, install, engine.trial_name, engine.Trial{
            .zigame_engine_trial = engine.format_version,
            .version = pending.version,
        });
    }
}

fn exists(io: std.Io, path: []const u8) bool {
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn record(options: FinishOptions, outcome: Outcome, version: []const u8, code: u32) Outcome {
    engine.writeMarker(options.allocator, options.io, options.install, result_name, ResultFile{
        .zigame_engine_msi = engine.format_version,
        .outcome = @tagName(outcome),
        .version = version,
        .exit_code = code,
    }) catch {};
    return outcome;
}

/// Copy the running program to `<work>/zigame-update-helper.exe`, the copy
/// that runs msiexec while the installed one is replaced. Caller frees.
pub fn placeHelper(allocator: Allocator, io: std.Io, install: *const Install, running_program: []const u8) ![]u8 {
    try install.ensureWork(io);
    const helper = try install.workPath(allocator, helper_name);
    errdefer allocator.free(helper);
    try copy_file.copyFile(Dir.cwd(), running_program, Dir.cwd(), helper, io, .{});
    return helper;
}

/// The word after the folder that starts zigame again once the helper is done.
pub const start_word = "start";

/// The helper's command line: `<helper> update finish-msi <install folder>
/// [start [<project>]]` (`start` when an editor handed over and wants zigame
/// back, on the project it had open; nothing else of its command line).
pub fn helperArgv(buffer: *[6][]const u8, helper: []const u8, install: *const Install, start_after: bool, project_dir: ?[]const u8) []const []const u8 {
    buffer.* = .{ helper, "update", "finish-msi", install.parent, start_word, project_dir orelse "" };
    if (!start_after) return buffer[0..4];
    return if (project_dir != null) buffer[0..6] else buffer[0..5];
}

test {
    _ = @import("update_engine_msi_tests.zig");
}
