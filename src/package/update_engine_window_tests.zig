//! **The updater window, end to end** (`update_engine_window.zig`): the
//! check and the download through a fake network, then Update and restart
//! with a fake window that writes down every state it is asked to show, the
//! swap, and a stand-in editor that takes the window's ticket and shows a
//! frame, ends at start, or never gets that far. Also the return after
//! failed starts, Go back from the window, and no display. Every install is a
//! temp folder; nothing starts a program and nothing opens a window.
const std = @import("std");
const engine = @import("update_engine.zig");
const run = @import("update_engine_run.zig");
const swap = @import("update_engine_swap.zig");
const handover = @import("update_engine_handover.zig");
const update = @import("update.zig");
const testing_support = @import("update_engine_testing.zig");
const sign = @import("manifest_sign.zig");
const msi = @import("update_engine_msi.zig");
const version_mod = @import("../version.zig");

const Kind = engine.Kind;
const Sandbox = testing_support.Sandbox;
const FakeNet = testing_support.FakeNet;
const FakeDoor = testing_support.FakeDoor;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// An install of `kind` running 1.1.0, a release of 1.2.0 on a fake network,
/// and a fake window.
const World = struct {
    sandbox: Sandbox,
    found: engine.Found,
    net: FakeNet = .{},
    public: sign.PublicText,
    app_check: testing_support.FakeAppCheck = .{},
    door: FakeDoor = .{},
    recorder: run.Recorder = .{},

    fn init(kind: Kind) !*World {
        const world = try allocator.create(World);
        errdefer allocator.destroy(world);
        world.* = .{ .sandbox = try Sandbox.init(), .found = undefined, .public = try testing_support.testPublic(7) };
        errdefer world.sandbox.deinit();
        world.found = .{ .install = try testing_support.installed(&world.sandbox, kind, "1.1.0") };
        try testing_support.serveRelease(&world.net, &world.sandbox, kind, "1.2.0", .{});
        world.door.found = &world.found;
        world.door.key = &world.public;
        run.recorder = &world.recorder;
        run.restart.clear();
        return world;
    }

    fn install(self: *World) *const engine.Install {
        return &self.found.install;
    }

    /// The check and the download, as the editor's update line runs them.
    fn download(self: *World) !void {
        var watch: update.Watch = .{};
        const staged = engine.stage(.{
            .allocator = allocator,
            .io = io,
            .fetcher = self.net.fetcher(),
            .install = self.install(),
            .public_key = &self.public,
            .current_version = "1.1.0",
            .manifest_url = testing_support.list_url,
            .app_check = self.app_check.check(),
            .watch = &watch,
        });
        try expectEqual(engine.Outcome.staged, staged.outcome);
        try expectEqual(watch.progress().total, watch.progress().received);
    }

    /// An editor of the install (borrowing its `found`: `close`, never
    /// `deinit`), with the fake window.
    fn editor(self: *World, version: []const u8) run.Edge {
        return .{
            .allocator = allocator,
            .io = io,
            .found = self.found,
            .current_version = version,
            .public_key = &self.public,
            .app_check = self.app_check.check(),
            .project_dir = "/projects/game",
            .door = self.door.door(),
        };
    }

    fn expectLive(self: *World, expected: []const u8) !void {
        const label = try testing_support.labelOf(self.install(), self.install().parent);
        defer allocator.free(label);
        try expectEqualStrings(expected, label);
    }

    fn expectNoTicketLeft(self: *World) !void {
        const folder = try self.install().workPath(allocator, engine.editors_dir_name);
        defer allocator.free(folder);
        var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| try expect(!std.mem.endsWith(u8, entry.name, ".start"));
    }

    fn deinit(self: *World) void {
        run.recorder = null;
        run.restart.clear();
        self.door.deinit();
        self.net.deinit();
        self.found.deinit(allocator);
        self.sandbox.deinit();
        allocator.destroy(self);
    }
};

/// The steps a forward swap tells, for every kind.
const forward_steps = "step verify\nstep unpack\nstep check\nstep place\n";

test "Update and restart end to end: the download, the window's steps, the swap, and the new editor's first frame closes the window" {
    for ([_]Kind{ .windows_folder, .linux_folder, .linux_appimage, .macos_app }) |kind| {
        const world = try World.init(kind);
        defer world.deinit();
        var edge = world.editor("1.1.0");
        try expectEqual(run.Before.run, edge.begin());
        try world.download();
        // The window opened only for the swap: nothing was asked of it yet.
        try expectEqualStrings("", world.door.said());

        run.restart.request();
        try expect(edge.end());
        try expectEqualStrings("open update 1.1.0 -> 1.2.0\n" ++ forward_steps ++ "step start\nshown\n", world.door.said());
        try world.expectLive("1.2.0");
        // One start, on the same project, handed the window's ticket.
        try expectEqual(@as(usize, 1), world.recorder.count);
        try expect(world.recorder.token != null);
        try expectEqualStrings("1.2.0", world.recorder.launchVersion());
        try world.expectNoTicketLeft();
        edge.close();
    }
}

test "a start that puts a waiting update in place shows the window, which stays until the program it starts shows a frame" {
    const world = try World.init(.linux_folder);
    defer world.deinit();
    try world.download();
    var edge = world.editor("1.1.0");
    try expectEqual(run.Before.relaunch, edge.begin());
    try expectEqualStrings("open update 1.1.0 -> 1.2.0\n" ++ forward_steps, world.door.said());
    try expect(edge.relaunch(&.{ "zigame", "game" }));
    try expectEqualStrings("open update 1.1.0 -> 1.2.0\n" ++ forward_steps ++ "step start\nshown\n", world.door.said());
    try world.expectLive("1.2.0");
    edge.close();
}

test "a new editor that ends at start is told in the window, whose Go back puts the kept version back and starts it" {
    const world = try World.init(.windows_folder);
    defer world.deinit();
    world.door.plays = &.{.ends_at_start};
    world.door.answers = &.{.go_back};
    var edge = world.editor("1.1.0");
    try expectEqual(run.Before.run, edge.begin());
    try world.download();
    run.restart.request();
    try expect(edge.end());
    try expectEqualStrings("open update 1.1.0 -> 1.2.0\n" ++ forward_steps ++
        \\step start
        \\fail exited (kept 1.1.0)
        \\chose go_back
        \\open go_back 1.2.0 -> 1.1.0
        \\step check_kept
        \\step place
        \\step start
        \\shown
        \\
    , world.door.said());
    try world.expectLive("1.1.0");
    try expectEqual(@as(usize, 2), world.recorder.count);
    try world.expectNoTicketLeft();
    edge.close();
}

test "a new editor that never shows a frame is told after the wait, and Close leaves it in place on trial" {
    const world = try World.init(.linux_appimage);
    defer world.deinit();
    world.door.plays = &.{.never_starts};
    var edge = world.editor("1.1.0");
    try expectEqual(run.Before.run, edge.begin());
    try world.download();
    run.restart.request();
    try expect(edge.end());
    try expectEqualStrings("open update 1.1.0 -> 1.2.0\n" ++ forward_steps ++
        \\step start
        \\fail too_long (kept 1.1.0)
        \\chose close
        \\close
        \\
    , world.door.said());
    try world.expectLive("1.2.0");
    try world.expectNoTicketLeft();
    var trial = engine.readMarker(engine.Trial, allocator, io, world.install(), engine.trial_name) orelse return error.NoTrial;
    defer trial.deinit();
    try expectEqualStrings("1.2.0", trial.value.version);
    edge.close();
}

test "a version that closes at start twice goes back by itself at the next start, and the window shows that" {
    const world = try World.init(.linux_folder);
    defer world.deinit();
    world.door.plays = &.{.ends_at_start};
    var first = world.editor("1.1.0");
    try expectEqual(run.Before.run, first.begin());
    try world.download();
    run.restart.request();
    try expect(first.end());
    first.close();
    run.restart.clear();
    try world.expectLive("1.2.0");

    // The person opens it again, and it closes at start again (no `end`).
    var second = world.editor("1.2.0");
    try expectEqual(run.Before.run, second.begin());
    second.close();

    // The next start goes back by itself, the window showing it.
    var third = world.editor("1.2.0");
    try expectEqual(run.Before.relaunch, third.begin());
    try expect(third.relaunch(&.{"zigame"}));
    try expectEqualStrings("open update 1.1.0 -> 1.2.0\n" ++ forward_steps ++
        \\step start
        \\fail exited (kept 1.1.0)
        \\chose close
        \\close
        \\open went_back_by_itself 1.2.0 -> 1.1.0
        \\step check_kept
        \\step place
        \\step start
        \\shown
        \\
    , world.door.said());
    try world.expectLive("1.1.0");
    third.close();
}

test "a Go back whose kept app's signature is refused is told in the window, with no Go back to it offered again" {
    const world = try World.init(.macos_app);
    defer world.deinit();
    try world.download();
    try expectEqual(swap.Outcome.swapped, swap.applyPending(.{
        .allocator = allocator,
        .io = io,
        .install = world.install(),
        .current_version = "1.1.0",
        .public_key = &world.public,
        .app_check = world.app_check.check(),
    }).outcome);
    _ = (try swap.requestGoBack(allocator, io, world.install())).?;
    world.app_check.refuse = error.GatekeeperRefused;
    var edge = world.editor("1.2.0");
    try expectEqual(run.Before.run, edge.begin());
    try expectEqualStrings(
        \\open go_back 1.2.0 -> 1.1.0
        \\step check_kept
        \\step check
        \\fail swap kept_refused (kept )
        \\chose close
        \\close
        \\
    , world.door.said());
    try world.expectLive("1.2.0");
    try expectEqual(@as(usize, 0), world.recorder.count);
    edge.close();
}

test "with no display the window is never asked anything more, and the update goes in as it always did" {
    const world = try World.init(.macos_app);
    defer world.deinit();
    world.door.no_display = true;
    var edge = world.editor("1.1.0");
    try expectEqual(run.Before.run, edge.begin());
    try world.download();
    run.restart.request();
    try expect(edge.end());
    try expectEqualStrings("", world.door.said());
    try world.expectLive("1.2.0");
    // No window waits, so the program started is handed no ticket.
    try expect(world.recorder.token == null);
    edge.close();
}

test "an editor started by the window takes its ticket at begin, and passes it on when it starts another program instead" {
    const world = try World.init(.linux_folder);
    defer world.deinit();
    var ticket = try handover.Ticket.create(allocator, io, world.install());
    defer ticket.deinit(allocator, io);

    // A program that finds an update waiting starts the new one instead of
    // opening: it takes nothing and hands the same ticket on.
    try world.download();
    var relaying: run.Edge = .{ .allocator = allocator, .io = io, .found = world.found, .current_version = "1.1.0", .public_key = &world.public, .shown_token = ticket.token };
    try expectEqual(run.Before.relaunch, relaying.begin());
    try expect(relaying.relaunch(&.{"zigame"}));
    try expectEqualStrings(&ticket.token, &(world.recorder.token orelse return error.NoToken));
    try expectEqual(handover.State.waiting, ticket.check(allocator, io));
    relaying.close();

    // The program it started opens: it holds the ticket until its first frame.
    var opening: run.Edge = .{ .allocator = allocator, .io = io, .found = world.found, .current_version = "1.2.0", .launch_counted = true, .public_key = &world.public, .shown_token = ticket.token };
    try expectEqual(run.Before.run, opening.begin());
    try expectEqual(handover.State.opening, ticket.check(allocator, io));
    opening.noteShown();
    try expectEqual(handover.State.shown, ticket.check(allocator, io));
    opening.close();
}

/// Windows Installer, faked: it puts the new version's files in place, as a
/// real install does, and succeeds.
const InstallingMsiexec = struct {
    folder: []const u8,
    calls: usize = 0,

    fn runner(self: *InstallingMsiexec) msi.Runner {
        return .{ .context = self, .run = runImpl };
    }

    fn runImpl(context: ?*anyopaque, _: std.mem.Allocator, _: std.Io, _: []const []const u8) anyerror!u32 {
        const self: *InstallingMsiexec = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        try testing_support.writeEntries(self.folder, .windows_msi, Kind.windows_msi.programName(), "1.2.0");
        return 0;
    }
};

test "an MSI install's update end to end: the editor hands over to the helper, whose window shows Windows Installer and stays until the new editor's frame" {
    const world = try World.init(.windows_msi);
    defer world.deinit();
    var edge = world.editor("1.1.0");
    try expectEqual(run.Before.run, edge.begin());
    try world.download();
    run.restart.request();
    // The editor hands the waiting .msi to the helper (which a test does not
    // start) and shows nothing itself: the helper's window does.
    _ = edge.end();
    edge.close();
    try expectEqualStrings("", world.door.said());
    const waiting = engine.readMarker(engine.Pending, allocator, io, world.install(), engine.pending_name) orelse return error.NothingWaits;
    waiting.deinit();

    var environ: std.process.Environ.Map = .init(allocator);
    defer environ.deinit();
    const home = try world.sandbox.join(&.{"home"});
    defer allocator.free(home);
    const local = try world.sandbox.join(&.{"local"});
    defer allocator.free(local);
    try environ.put("HOME", home);
    try environ.put("LOCALAPPDATA", local);
    var msiexec: InstallingMsiexec = .{ .folder = world.install().parent };
    const outcome = run.finishMsi(.{
        .allocator = allocator,
        .io = io,
        .folder = world.install().parent,
        .start_after = true,
        .project_dir = "/projects/game",
        .environ = &environ,
        .runner = msiexec.runner(),
        .public_key = &world.public,
        .wait_ms = 0,
        .door = world.door.door(),
    });
    try expectEqual(msi.Outcome.installed, outcome);
    try expectEqual(@as(usize, 1), msiexec.calls);
    try expectEqualStrings("open msi_update " ++ version_mod.engine ++ " -> 1.2.0\n" ++
        \\step wait_close
        \\step verify
        \\step msi_install
        \\step start
        \\shown
        \\
    , world.door.said());
    try world.expectLive("1.2.0");
    // The helper started zigame again, handed the window's ticket.
    try expectEqual(@as(usize, 1), world.recorder.count);
    try expect(world.recorder.token != null);
    try world.expectNoTicketLeft();
}
