//! Housekeeping for single-file games (`prune.zig`, docs/PACKAGING.md →
//! "Where it unpacks, and when"): old unpacked versions go, the one in use
//! and the newest stay, links are never followed, and the player's saves
//! survive every update. Core tier: part of `zig build test`.
const std = @import("std");
const builtin = @import("builtin");
const bundle = @import("bundle.zig");
const launch = @import("launch.zig");
const single_file = @import("single_file.zig");
const update = @import("update.zig");
const sign = @import("manifest_sign.zig");
const project_mod = @import("../project/project.zig");
const manifest_mod = @import("../project/manifest.zig");
const save_paths = @import("../save/paths.zig");
const support = @import("signing_test_support.zig");
const prune = @import("prune.zig");
const patient_lock = @import("../util/patient_lock.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const is_windows = builtin.os.tag == .windows;

test "three updates keep the player's saves, and the third start prunes the oldest unpacked version" {
    // The whole life of a single-file game on a player's machine: 1.0.0 is
    // installed and played and the player saves; 1.0.1 and then 1.0.2 arrive
    // through the updater (fetched, verified, staged, swapped in on the next
    // start — `update.zig`), and each start unpacks its version. Saves live in
    // the per-user data directory (docs/PROJECT_FORMAT.md → "Saves"), here
    // put BESIDE the games folder the way `$XDG_DATA_HOME/zigame/` has them,
    // the arrangement that would suffer first from a careless clean-up.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const data = try sandbox.sub("data");
    defer allocator.free(data);
    const games = single_file.gamesDirWith(allocator, if (is_windows) .{ .local_app_data = data } else .{ .xdg_data_home = data }).?;
    defer allocator.free(games);
    const save_env: save_paths.Env = if (is_windows) .{ .app_data = data } else .{ .xdg_data_home = data };

    var release = try Release.init(&sandbox);
    defer release.deinit();

    // 1.0.0, installed by hand and played once.
    try release.publish("1.0.0");
    try release.install();
    const first_dir = try release.start(games);
    defer allocator.free(first_dir);

    // The player saves. The folder is the one a packaged game resolves: the
    // project's own name, slugged, under the per-user data directory.
    const saves = try release.saveDir(first_dir, save_env);
    defer allocator.free(saves);
    try expect(std.mem.startsWith(u8, saves, data));
    const slot = try std.fs.path.join(allocator, &.{ saves, "slot1.json" });
    defer allocator.free(slot);
    const save_bytes = "{\"zigame_save\":1,\"variables\":{\"coins\":42}}\n";
    try std.Io.Dir.cwd().createDirPath(io, saves);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = slot, .data = save_bytes });

    // 1.0.1 and 1.0.2, each through the updater's own stage and swap.
    try release.publish("1.0.1");
    try release.updateFrom(first_dir);
    const second_dir = try release.start(games);
    defer allocator.free(second_dir);
    try release.publish("1.0.2");
    try release.updateFrom(second_dir);
    const third_dir = try release.start(games);
    defer allocator.free(third_dir);

    // Three different payloads, three folders…
    try expect(!std.mem.eql(u8, first_dir, second_dir));
    try expect(!std.mem.eql(u8, second_dir, third_dir));
    // …of which the start of 1.0.2 kept itself and the newest other one, and
    // removed the oldest.
    try expect(!exists(first_dir));
    try expect(exists(second_dir));
    try expect(exists(third_dir));

    // The save is where it was, byte for byte, and 1.0.2 resolves the same
    // folder: the game's name did not change, so neither did its saves.
    const kept = try std.Io.Dir.cwd().readFileAlloc(io, slot, allocator, .limited(1 << 16));
    defer allocator.free(kept);
    try expectEqualStrings(save_bytes, kept);
    const saves_now = try release.saveDir(third_dir, save_env);
    defer allocator.free(saves_now);
    try expectEqualStrings(saves, saves_now);
}

// ─── The rules, one at a time ────────────────────────────────────────────────

test "a start keeps the running version and the newest two, and removes the rest" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const games = try sandbox.sub("games");
    defer allocator.free(games);

    // Five versions unpacked at five different times; the player is running
    // the second-oldest (a copy of an older file they kept).
    const ids = [_][]const u8{ "1111111111111111", "2222222222222222", "3333333333333333", "4444444444444444", "5555555555555555" };
    for (ids, 0..) |id, index| try fakeVersion(games, "My Game", id, @intCast(index + 1));

    const pruned = prune.pruneIn(allocator, io, games, "My Game", ids[1], prune.default_keep);
    try expectEqual(@as(usize, 2), pruned.deleted);
    try expectEqual(@as(usize, 3), pruned.kept);
    try expect(!try hasVersion(games, "My Game", ids[0]));
    try expect(try hasVersion(games, "My Game", ids[1])); // running
    try expect(!try hasVersion(games, "My Game", ids[2]));
    try expect(try hasVersion(games, "My Game", ids[3])); // newest two
    try expect(try hasVersion(games, "My Game", ids[4]));
}

test "a version a running copy holds is never removed" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const games = try sandbox.sub("games");
    defer allocator.free(games);
    try fakeVersion(games, "My Game", "aaaaaaaaaaaaaaaa", 1);
    try fakeVersion(games, "My Game", "bbbbbbbbbbbbbbbb", 2);

    // 1.0.0 is still open in another window while 1.0.1 starts.
    const old = try versionDir(games, "My Game", "aaaaaaaaaaaaaaaa");
    defer allocator.free(old);
    var held = try prune.hold(allocator, io, old);
    const while_held = prune.pruneIn(allocator, io, games, "My Game", "bbbbbbbbbbbbbbbb", 0);
    try expectEqual(@as(usize, 1), while_held.in_use);
    try expectEqual(@as(usize, 0), while_held.deleted);
    try expect(try hasVersion(games, "My Game", "aaaaaaaaaaaaaaaa"));

    // Closed, it goes at the next start.
    held.release();
    const after = prune.pruneIn(allocator, io, games, "My Game", "bbbbbbbbbbbbbbbb", 0);
    try expectEqual(@as(usize, 1), after.deleted);
    try expect(!try hasVersion(games, "My Game", "aaaaaaaaaaaaaaaa"));
}

/// A start that wants a version somebody else has the lock of.
const Holder = struct {
    dir: []const u8,
    held: anyerror!prune.InUse = error.StillWaiting,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Holder) void {
        self.held = prune.hold(std.heap.page_allocator, io, self.dir);
        self.done.store(true, .release);
    }
};

test "a start whose version a clean-up hangs on does not wait for ever" {
    const usual = patient_lock.quiet_ms;
    patient_lock.quiet_ms = 300;
    defer patient_lock.quiet_ms = usual;
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const games = try sandbox.sub("games");
    defer allocator.free(games);
    try fakeVersion(games, "My Game", "aaaaaaaaaaaaaaaa", 1);
    const dir = try versionDir(games, "My Game", "aaaaaaaaaaaaaaaa");
    defer allocator.free(dir);
    const path = try std.mem.concat(allocator, u8, &.{ dir, prune.lock_suffix });
    defer allocator.free(path);
    const lock = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .lock = .exclusive });
    var start: Holder = .{ .dir = dir };
    const thread = std.Thread.spawn(.{}, Holder.run, .{&start}) catch |err| {
        lock.close(io);
        return err;
    };
    const began: std.Io.Timestamp = .now(io, .awake);
    while (!start.done.load(.acquire) and began.durationTo(.now(io, .awake)).toMilliseconds() < 20_000) std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    const went_on = start.done.load(.acquire);
    lock.close(io);
    thread.join();
    if (start.held) |held| {
        var taken = held;
        taken.release();
    } else |_| {}
    try expect(went_on);
    try std.testing.expectError(error.Busy, start.held);
}

test "a running start holds its own folder until it ends" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var release = try Release.init(&sandbox);
    defer release.deinit();
    try release.publish("1.0.0");
    try release.install();
    const games = try sandbox.sub("games");
    defer allocator.free(games);

    const exe_path = try std.fs.path.join(allocator, &.{ release.install_dir, Release.exe_name });
    defer allocator.free(exe_path);
    var damage: single_file.Damage = undefined;
    var running = (try single_file.launchIn(allocator, io, exe_path, games, &damage)).?;
    try expect(running.in_use != null);

    // Another version's start, with nothing to keep but itself, cannot take
    // this one while it plays…
    const while_playing = prune.pruneIn(allocator, io, games, "My Game", "ffffffffffffffff", 0);
    try expectEqual(@as(usize, 1), while_playing.in_use);
    try expect(exists(running.dir));
    const dir = try allocator.dupe(u8, running.dir);
    defer allocator.free(dir);
    // …and can once it has ended.
    running.deinit();
    const after = prune.pruneIn(allocator, io, games, "My Game", "ffffffffffffffff", 0);
    try expectEqual(@as(usize, 1), after.deleted);
    try expect(!exists(dir));
}

test "only this game's own complete folders are candidates" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const games = try sandbox.sub("games");
    defer allocator.free(games);

    // Look-alikes: another game, a longer name, upper-case and short ids.
    try fakeVersion(games, "Other", "0123456789abcdef", 1);
    try fakeVersion(games, "My Game 2", "0123456789abcdef", 1);
    try fakeVersion(games, "My Game", "0123456789ABCDEF", 1);
    try fakeVersion(games, "My Game", "0123456789abcde", 1);
    // One of ours, half unpacked (no marker): perhaps unpacking right now.
    const half = try versionDir(games, "My Game", "cccccccccccccccc");
    defer allocator.free(half);
    try writeFile(half, "zigame-launch.json", "{}");
    // A FILE with a version's name.
    try writeFile(games, "My Game-dddddddddddddddd", "not a folder");

    const pruned = prune.pruneIn(allocator, io, games, "My Game", "ffffffffffffffff", 0);
    try expectEqual(@as(usize, 0), pruned.deleted);
    try expectEqual(@as(usize, 0), pruned.failed);
    try expect(try hasVersion(games, "Other", "0123456789abcdef"));
    try expect(try hasVersion(games, "My Game 2", "0123456789abcdef"));
    try expect(try hasVersion(games, "My Game", "0123456789ABCDEF"));
    try expect(try hasVersion(games, "My Game", "0123456789abcde"));
    try expect(exists(half));
}

test "a link is never followed out of the games folder" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const games = try sandbox.sub("games");
    defer allocator.free(games);
    // Somewhere the pruner must never reach, dressed up as a complete version.
    const elsewhere = try sandbox.sub("elsewhere");
    defer allocator.free(elsewhere);
    try writeFile(elsewhere, single_file.marker_name, "looks unpacked");
    try writeFile(elsewhere, "precious.txt", "keep me");

    // A version-named link to it, and an old version with a link inside.
    try std.Io.Dir.cwd().createDirPath(io, games);
    const link = try versionDir(games, "My Game", "aaaaaaaaaaaaaaaa");
    defer allocator.free(link);
    try makeDirLink(elsewhere, link);
    try fakeVersion(games, "My Game", "bbbbbbbbbbbbbbbb", 1);
    const old = try versionDir(games, "My Game", "bbbbbbbbbbbbbbbb");
    defer allocator.free(old);
    const inner = try std.fs.path.join(allocator, &.{ old, "assets-link" });
    defer allocator.free(inner);
    try makeDirLink(elsewhere, inner);

    const pruned = prune.pruneIn(allocator, io, games, "My Game", "ffffffffffffffff", 0);
    // The old version went — its inner link removed, not descended into…
    try expectEqual(@as(usize, 1), pruned.deleted);
    try expect(!exists(old));
    // …and neither link's target lost anything.
    try expect(exists(link));
    const precious = try std.fs.path.join(allocator, &.{ elsewhere, "precious.txt" });
    defer allocator.free(precious);
    const kept = try std.Io.Dir.cwd().readFileAlloc(io, precious, allocator, .limited(64));
    defer allocator.free(kept);
    try expectEqualStrings("keep me", kept);
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

/// `<games>/<name>-<id>` (caller frees).
fn versionDir(games: []const u8, name: []const u8, id: []const u8) ![]u8 {
    return single_file.extractionDirIn(allocator, games, name, id);
}

/// A complete unpacked version: a launch file, a game folder and the marker,
/// with the marker's time set to `when` seconds after the epoch.
fn fakeVersion(games: []const u8, name: []const u8, id: []const u8, when: i64) !void {
    const dir = try versionDir(games, name, id);
    defer allocator.free(dir);
    try writeFile(dir, launch.file_name, "{\"zigame_launch\":1}");
    const game = try std.fs.path.join(allocator, &.{ dir, "game" });
    defer allocator.free(game);
    try writeFile(game, "project.json", "{}");
    try writeFile(dir, single_file.marker_name, "digest\n");
    const marker = try std.fs.path.join(allocator, &.{ dir, single_file.marker_name });
    defer allocator.free(marker);
    // Through an open file: `Dir.setTimestamps` is still a TODO panic on
    // Windows in the pinned Zig; `File.setTimestamps` is implemented.
    const file = try std.Io.Dir.cwd().openFile(io, marker, .{ .mode = .read_write });
    defer file.close(io);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, when) * std.time.ns_per_s } } });
}

fn hasVersion(games: []const u8, name: []const u8, id: []const u8) !bool {
    const dir = try versionDir(games, name, id);
    defer allocator.free(dir);
    return exists(dir);
}

fn writeFile(dir: []const u8, name: []const u8, contents: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const path = try std.fs.path.join(allocator, &.{ dir, name });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = contents });
}

/// A directory symlink at `link` to `target`. Windows needs Developer Mode
/// or an elevated process for one; without either the test is skipped.
fn makeDirLink(target: []const u8, link: []const u8) !void {
    std.Io.Dir.cwd().symLink(io, target, link, .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
}

fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// One game, published again and again with the same update key, and one
/// install of it that the updater keeps current.
const Release = struct {
    sandbox: *Sandbox,
    project_dir: []u8,
    executable: []u8,
    install_dir: []u8,
    /// The newest `zigame build --single-file --update` result.
    built: ?bundle.Result = null,

    const base_url = "https://example.test/mygame";
    const exe_name = "My Game" ++ update.single_file_extension;

    fn init(sandbox: *Sandbox) !Release {
        const project_dir = try sandbox.sub("project");
        errdefer allocator.free(project_dir);
        var created = try project_mod.Project.createWithOptions(allocator, project_dir, "sandbox3d", "My Game", .{ .git = false });
        created.deinit();
        try sign.writeSecret(allocator, io, project_dir, sign.generate(io));
        const executable = try sandbox.sub("zigame.exe");
        errdefer allocator.free(executable);
        try support.writeMinimalPe(allocator, io, executable);
        const install_dir = try sandbox.sub("install");
        errdefer allocator.free(install_dir);
        try std.Io.Dir.cwd().createDirPath(io, install_dir);
        return .{ .sandbox = sandbox, .project_dir = project_dir, .executable = executable, .install_dir = install_dir };
    }

    fn deinit(self: *Release) void {
        if (self.built) |*result| result.deinit();
        allocator.free(self.project_dir);
        allocator.free(self.executable);
        allocator.free(self.install_dir);
    }

    /// Set the project's version and build it as a signed single-file update.
    fn publish(self: *Release, version: []const u8) !void {
        const manifest_path = try std.fs.path.join(allocator, &.{ self.project_dir, manifest_mod.file_name });
        defer allocator.free(manifest_path);
        const contents = try std.fmt.allocPrint(allocator,
            \\{{"name":"My Game","engine":"{s}","default_scene":"scenes/main.json","version":"{s}"}}
        , .{ manifest_mod.engine_version, version });
        defer allocator.free(contents);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = manifest_path, .data = contents });

        if (self.built) |*result| result.deinit();
        self.built = null;
        const out_dir = try std.fmt.allocPrint(allocator, "{s}{c}dist-{s}", .{ self.sandbox.path(), std.fs.path.sep, version });
        defer allocator.free(out_dir);
        self.built = try bundle.build(.{
            .allocator = allocator,
            .io = io,
            .project_dir = self.project_dir,
            .out_dir = out_dir,
            .executable = self.executable,
            .customize_windows_executable = false,
            .single_file = true,
            .update_url = base_url,
        }, null);
    }

    /// Copy the newest single file into the install folder, as a download would.
    fn install(self: *Release) !void {
        const target = try std.fs.path.join(allocator, &.{ self.install_dir, exe_name });
        defer allocator.free(target);
        try std.Io.Dir.cwd().copyFile(self.built.?.single_file.?.path, std.Io.Dir.cwd(), target, io, .{});
    }

    /// Start the installed game the way its launcher does: swap in a staged
    /// update, sweep the old image, then unpack (and whatever else a start
    /// does). Returns the folder it plays from (caller frees).
    fn start(self: *Release, games: []const u8) ![]u8 {
        _ = update.applyPendingIn(allocator, io, self.install_dir, exe_name);
        update.sweepIn(allocator, io, self.install_dir, exe_name);
        const exe_path = try std.fs.path.join(allocator, &.{ self.install_dir, exe_name });
        defer allocator.free(exe_path);
        var damage: single_file.Damage = undefined;
        var prepared = (try single_file.launchIn(allocator, io, exe_path, games, &damage)).?;
        defer prepared.deinit();
        return allocator.dupe(u8, prepared.dir);
    }

    /// The running version checks for an update against the newest publish,
    /// through a fetcher that answers from the published files.
    fn updateFrom(self: *Release, running_dir: []const u8) !void {
        var found = (try launch.findIn(allocator, io, running_dir)).?;
        defer found.deinit(allocator);
        const published = &self.built.?.update.?;
        var fetcher = FileFetcher{ .routes = .{
            .{ .url = published.manifest_url, .path = published.manifest_path },
            .{ .url = published.artefact_url, .path = published.artefact_path },
        } };
        const outcome = update.runForLaunch(allocator, io, fetcher.fetcher(), .{ .exe_dir = self.install_dir, .one_file = exe_name }, found.config());
        try expectEqual(update.Outcome.available, outcome);
    }

    /// Where the game unpacked at `dir` keeps its saves: its project's own
    /// name through `save/paths.zig`, as `Session.saveRoot` resolves it for a
    /// read-only (packaged) project. Caller frees.
    fn saveDir(self: *const Release, dir: []const u8, env: save_paths.Env) ![]u8 {
        _ = self;
        const project_dir = try std.fs.path.join(allocator, &.{ dir, "game" });
        defer allocator.free(project_dir);
        var project = try project_mod.Project.openWith(allocator, project_dir, .{ .side_files = false });
        defer project.deinit();
        return save_paths.saveDirWith(allocator, env, project.manifest().name) orelse error.NoDataDirectory;
    }
};

/// A fetcher that answers two URLs from files on disk.
const FileFetcher = struct {
    routes: [2]Route,

    const Route = struct { url: []const u8, path: []const u8 };

    fn fetcher(self: *FileFetcher) update.Fetcher {
        return .{ .context = self, .vtable = &.{ .fetch = fetchImpl } };
    }

    fn fetchImpl(context: *anyopaque, url: []const u8, sink: *std.Io.Writer) update.FetchError!void {
        const self: *FileFetcher = @ptrCast(@alignCast(context));
        for (self.routes) |route| {
            if (!std.mem.eql(u8, route.url, url)) continue;
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, route.path, allocator, .limited(1 << 26)) catch return update.FetchError.FetchFailed;
            defer allocator.free(bytes);
            sink.writeAll(bytes) catch return update.FetchError.WriteFailed;
            return;
        }
        return update.FetchError.FetchFailed;
    }
};

/// A temp directory plus its absolute path.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        sandbox.len = try sandbox.tmp.dir.realPath(io, &sandbox.buffer);
        return sandbox;
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }

    fn path(self: *const Sandbox) []const u8 {
        return self.buffer[0..self.len];
    }

    /// An absolute path under the sandbox. Caller frees.
    fn sub(self: *const Sandbox, relative: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.path(), relative });
    }
};
