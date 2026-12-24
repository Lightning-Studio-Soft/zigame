//! Tests for what could turn zigame's own update against the person using it
//! (docs/PACKAGING.md → "zigame updates itself"): someone else who can write
//! a folder beside the install, a file changed after it was checked, an old
//! signed list served again, a rename that fails or a crash at any step, two
//! processes at once, a restart that would repeat what the editor already did.
//! Every install is a temp folder, the network is a fake, and nothing starts
//! a program.
const std = @import("std");
const builtin = @import("builtin");
const engine = @import("update_engine.zig");
const swap = @import("update_engine_swap.zig");
const run = @import("update_engine_run.zig");
const msi = @import("update_engine_msi.zig");
const update = @import("update.zig");
const testing_support = @import("update_engine_testing.zig");
const sign = @import("manifest_sign.zig");
const folder_walk = @import("../util/folder_walk.zig");

const Kind = engine.Kind;
const Sandbox = testing_support.Sandbox;
const FakeNet = testing_support.FakeNet;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

/// An install of `kind` running 1.1.0, with 1.2.0 staged from a list signed
/// by the test key.
const World = struct {
    sandbox: Sandbox,
    install: engine.Install,
    public: sign.PublicText,
    app_check: testing_support.FakeAppCheck = .{},

    fn init(world: *World, kind: Kind) !void {
        world.* = .{ .sandbox = try Sandbox.init(), .install = undefined, .public = try testing_support.testPublic(7) };
        errdefer world.sandbox.deinit();
        world.install = try testing_support.installed(&world.sandbox, kind, "1.1.0");
        errdefer world.install.deinit(allocator);
        var net: FakeNet = .{};
        defer net.deinit();
        try testing_support.serveRelease(&net, &world.sandbox, kind, "1.2.0", .{});
        const staged = engine.stage(.{
            .allocator = allocator,
            .io = io,
            .fetcher = net.fetcher(),
            .install = &world.install,
            .public_key = &world.public,
            .current_version = "1.1.0",
            .manifest_url = testing_support.list_url,
            .app_check = world.app_check.check(),
        });
        try expectEqual(engine.Outcome.staged, staged.outcome);
    }

    fn options(self: *World, current: []const u8) swap.Options {
        return .{
            .allocator = allocator,
            .io = io,
            .install = &self.install,
            .current_version = current,
            .public_key = &self.public,
            .app_check = self.app_check.check(),
        };
    }

    /// The version every entry in place says it is, "mixed" or "missing".
    fn live(self: *const World, buffer: []u8) ![]const u8 {
        return labelOfSet(&self.install, self.install.parent, buffer);
    }

    fn kept(self: *const World, buffer: []u8) ![]const u8 {
        const previous = try self.install.sidePath(allocator, engine.previous_dir_name);
        defer allocator.free(previous);
        return labelOfSet(&self.install, previous, buffer);
    }

    fn has(self: *const World, name: []const u8) bool {
        const path = self.install.workPath(allocator, name) catch return false;
        defer allocator.free(path);
        return testing_support.exists(path);
    }

    fn deinit(self: *World) void {
        self.install.deinit(allocator);
        self.sandbox.deinit();
    }
};

fn labelOfSet(install: *const engine.Install, folder: []const u8, buffer: []u8) ![]const u8 {
    const program = try testing_support.labelOf(install, folder);
    defer allocator.free(program);
    if (program.len == 0) return "missing";
    const others: []const []const u8 = switch (install.kind) {
        .windows_folder, .linux_folder, .windows_msi => &engine.licence_names,
        .macos_app => &.{"Contents/Info.plist"},
        .linux_appimage => &.{},
    };
    for (others) |name| {
        const path = if (install.kind == .macos_app)
            try std.fs.path.join(allocator, &.{ folder, install.entry_name, name })
        else
            try std.fs.path.join(allocator, &.{ folder, name });
        defer allocator.free(path);
        const text = testing_support.readFile(path) orelse return "missing";
        defer allocator.free(text);
        if (!std.mem.eql(u8, text, program)) return "mixed";
    }
    @memcpy(buffer[0..program.len], program);
    return buffer[0..program.len];
}

const swappable = [_]Kind{ .windows_folder, .linux_folder, .macos_app, .linux_appimage };

fn pathIn(folder: []const u8, name: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ folder, name });
}

// ─── A rename that fails, a crash ────────────────────────────────────────────

test "a step that fails, and a put-back that fails too, never lose the old version: the next start puts it back" {
    for (swappable) |kind| {
        var at: usize = 0;
        while (at < 24) : (at += 1) {
            var world: World = undefined;
            try world.init(kind);
            defer world.deinit();
            var options = world.options("1.1.0");
            options.fail_at = at;
            options.fail_undo = true;
            const result = swap.applyPending(options);
            if (result.outcome == .swapped) break;
            // The next start: whatever the failure left, a version is whole.
            const recovered = swap.recoverInterrupted(world.options("1.1.0"));
            try expect(recovered.outcome != .damaged);
            var buffer: [64]u8 = undefined;
            const now = try world.live(&buffer);
            if (!std.mem.eql(u8, now, "1.1.0") and !std.mem.eql(u8, now, "1.2.0")) {
                std.debug.print("{s}, failing step {d} and its put-back: {s} in place\n", .{ @tagName(kind), at, now });
                return error.TestUnexpectedResult;
            }
        }
    }
}

/// Where a swap holds the version going out while it moves.
fn programOut(world: *const World) ![]u8 {
    const outgoing = try world.install.sidePath(allocator, swap.outgoing_dir_name);
    defer allocator.free(outgoing);
    return world.install.programIn(allocator, outgoing);
}

test "a crash at any step of the swap leaves a program at the install path, and the next start makes the set whole" {
    for (swappable) |kind| {
        var at: usize = 0;
        while (at < 24) : (at += 1) {
            var world: World = undefined;
            try world.init(kind);
            defer world.deinit();
            var options = world.options("1.1.0");
            options.crash_at = at;
            const result = swap.applyPending(options);
            if (result.outcome == .swapped) break;
            // Right after the crash, before anything is put back: the person's
            // shortcut still finds a program, renamed over in one call. The
            // exceptions are Windows' running program (never renamed over)
            // and the app (a folder): each moves out and the new one in, two
            // calls apart, and between them the one going out is whole in the
            // side folder, where the next start takes it back from.
            const program = try world.install.programIn(allocator, world.install.parent);
            defer allocator.free(program);
            const two_calls = kind == .windows_folder or kind == .macos_app;
            if (!testing_support.exists(program)) {
                const out = try programOut(&world);
                defer allocator.free(out);
                if (!two_calls or !testing_support.exists(out)) {
                    std.debug.print("{s}, crash at step {d}: no program at the install path\n", .{ @tagName(kind), at });
                    return error.TestUnexpectedResult;
                }
            }
            if (kind == .windows_folder or kind == .linux_folder) for (engine.licence_names) |name| {
                const licence = try pathIn(world.install.parent, name);
                defer allocator.free(licence);
                if (!testing_support.exists(licence)) {
                    std.debug.print("{s}, crash at step {d}: {s} missing from the install\n", .{ @tagName(kind), at, name });
                    return error.TestUnexpectedResult;
                }
            };
            const recovered = swap.recoverInterrupted(world.options("1.1.0"));
            try expect(recovered.outcome != .damaged);
            var buffer: [64]u8 = undefined;
            const now = try world.live(&buffer);
            if (!std.mem.eql(u8, now, "1.1.0") and !std.mem.eql(u8, now, "1.2.0")) {
                std.debug.print("{s}, crash at step {d}, then the next start: {s} in place\n", .{ @tagName(kind), at, now });
                return error.TestUnexpectedResult;
            }
        }
    }
}

// ─── Someone else's files ────────────────────────────────────────────────────

test "the work folder is the person's own, never beside the install, and finding the install writes nothing there" {
    for (Kind.all) |kind| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        var install = try testing_support.installed(&sandbox, kind, "1.1.0");
        defer install.deinit(allocator);
        const home = try sandbox.join(&.{"home"});
        defer allocator.free(home);
        const local = try sandbox.join(&.{"local"});
        defer allocator.free(local);
        if (!std.mem.startsWith(u8, install.work, home) and !std.mem.startsWith(u8, install.work, local)) {
            std.debug.print("{s}: work folder {s}\n", .{ @tagName(kind), install.work });
            return error.TestUnexpectedResult;
        }
        try expect(!std.mem.startsWith(u8, install.work, install.parent));
        const beside = try pathIn(install.parent, engine.work_dir_name);
        defer allocator.free(beside);
        try expect(!testing_support.exists(beside));
    }
}

test "an editor's start with nothing waiting writes nothing beside the install" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const found: engine.Found = .{ .install = try testing_support.installed(&sandbox, .linux_folder, "1.1.0") };
    var edge: run.Edge = .{ .allocator = allocator, .io = io, .found = found, .current_version = "1.1.0" };
    defer edge.deinit();
    try expectEqual(run.Before.run, edge.begin());
    const beside = try pathIn(edge.install().?.parent, engine.work_dir_name);
    defer allocator.free(beside);
    try expect(!testing_support.exists(beside));
}

/// Plant a whole "update" the way the old work folder held one: a marker and
/// a set whose program matches it.
fn plantUpdate(folder: []const u8, kind: Kind, label: []const u8) !void {
    const set = try std.fs.path.join(allocator, &.{ folder, engine.staged_dir_name, label, "set" });
    defer allocator.free(set);
    try testing_support.writeEntries(set, kind, kind.programName(), label);
    var buffer: [128]u8 = undefined;
    const program = testing_support.programBytes(&buffer, kind, label);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(program, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const marker = try std.fmt.allocPrint(allocator, "{{\"zigame_engine_update\":1,\"version\":\"{s}\",\"kind\":\"{s}\",\"sha256\":\"{s}\",\"size\":{d}}}", .{ label, @tagName(kind), &hex, program.len });
    defer allocator.free(marker);
    const marker_path = try pathIn(folder, engine.pending_name);
    defer allocator.free(marker_path);
    try testing_support.writeFile(marker_path, marker);
}

test "an update someone planted beside the install is never put in place" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_folder, "1.1.0");
    defer install.deinit(allocator);
    const beside = try pathIn(install.parent, engine.work_dir_name);
    defer allocator.free(beside);
    try plantUpdate(beside, .linux_folder, "9.9.9");
    const public = try testing_support.testPublic(7);
    const result = swap.applyPending(.{ .allocator = allocator, .io = io, .install = &install, .current_version = "1.1.0", .public_key = &public });
    try expectEqual(swap.Outcome.nothing, result.outcome);
    const label = try testing_support.labelOf(&install, install.parent);
    defer allocator.free(label);
    try expectEqualStrings("1.1.0", label);
}

/// Rewrite every file staged under the work folder with another program,
/// and the marker with that program's digest: what a writer of the folder
/// could do between the download and the swap.
fn tamperStaged(world: *World) !void {
    const staged = try world.install.workPath(allocator, engine.staged_dir_name);
    defer allocator.free(staged);
    var dir = try Dir.cwd().openDir(io, staged, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, io);
    var buffer: [128]u8 = undefined;
    const evil = testing_support.programBytes(&buffer, world.install.kind, "6.6.6");
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        try dir.writeFile(io, .{ .sub_path = entry.path, .data = evil });
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(evil, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const marker = try std.fmt.allocPrint(allocator, "{{\"zigame_engine_update\":1,\"version\":\"1.2.0\",\"kind\":\"{s}\",\"sha256\":\"{s}\",\"size\":{d}}}", .{ @tagName(world.install.kind), &hex, evil.len });
    defer allocator.free(marker);
    const marker_path = try world.install.workPath(allocator, engine.pending_name);
    defer allocator.free(marker_path);
    try testing_support.writeFile(marker_path, marker);
}

test "a staged update changed after staging, marker and all, is refused against the signed list" {
    for (swappable) |kind| {
        var world: World = undefined;
        try world.init(kind);
        defer world.deinit();
        try tamperStaged(&world);
        const result = swap.applyPending(world.options("1.1.0"));
        if (result.outcome != .refused) {
            std.debug.print("{s}: a tampered update ended {s}\n", .{ @tagName(kind), @tagName(result.outcome) });
            return error.TestUnexpectedResult;
        }
        var buffer: [64]u8 = undefined;
        try expectEqualStrings("1.1.0", try world.live(&buffer));
    }
}

test "the work folder is the person's alone (POSIX)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var world: World = undefined;
    try world.init(.linux_folder);
    defer world.deinit();
    const stat = try Dir.cwd().statFile(io, world.install.work, .{ .follow_symlinks = false });
    try expectEqual(std.Io.File.Kind.directory, stat.kind);
    try expectEqual(@as(u32, 0), @as(u32, @intCast(stat.permissions.toMode() & 0o077)));
}

// ─── macOS: the whole app, at the swap and at Go back ───────────────────────

test "codesign failing on the running app skips the team check only when that app is not signed at all" {
    const signed_a: engine.ToolSaid = .{ .ran = true, .output = "Identifier=zigame\nTeamIdentifier=AAAA111111" };
    const signed_b: engine.ToolSaid = .{ .ran = true, .output = "Identifier=zigame\nTeamIdentifier=BBBB222222" };
    try engine.teamVerdict(signed_a, signed_a);
    try expectError(error.OtherTeam, engine.teamVerdict(signed_a, signed_b));
    // A development copy: nothing to compare with.
    try engine.teamVerdict(.{ .ran = false, .output = "zigame.app: code object is not signed at all" }, signed_b);
    // codesign failing for any other reason is no proof the app is unsigned.
    try expectError(error.SignatureInvalid, engine.teamVerdict(.{ .ran = false, .output = "zigame.app: invalid signature (code or signature have been modified)" }, signed_a));
    try expectError(error.SignatureInvalid, engine.teamVerdict(.{ .ran = false, .output = "" }, signed_a));
    // A signed running app never takes an unsigned one.
    try expectError(error.OtherTeam, engine.teamVerdict(signed_a, .{ .ran = true, .output = "TeamIdentifier=not set" }));
}

test "the app is checked again at the swap, and the kept one again at Go back" {
    {
        var world: World = undefined;
        try world.init(.macos_app);
        defer world.deinit();
        world.app_check.refuse = error.SignatureInvalid;
        const calls = world.app_check.calls;
        const result = swap.applyPending(world.options("1.1.0"));
        try expectEqual(swap.Outcome.refused, result.outcome);
        try expect(world.app_check.calls > calls);
        var buffer: [64]u8 = undefined;
        try expectEqualStrings("1.1.0", try world.live(&buffer));
    }
    {
        var world: World = undefined;
        try world.init(.macos_app);
        defer world.deinit();
        try expectEqual(swap.Outcome.swapped, swap.applyPending(world.options("1.1.0")).outcome);
        _ = (try swap.requestGoBack(allocator, io, &world.install)).?;
        world.app_check.refuse = error.SignatureInvalid;
        const result = swap.applyPending(world.options("1.2.0"));
        try expectEqual(swap.Outcome.kept_refused, result.outcome);
        var buffer: [64]u8 = undefined;
        try expectEqualStrings("1.2.0", try world.live(&buffer));
    }
}

test "a kept app whose signature is refused at Go back is deleted, so Go back is not offered again" {
    for ([_]engine.AppCheckError{ error.SignatureInvalid, error.GatekeeperRefused, error.OtherTeam }) |refusal| {
        var world: World = undefined;
        try world.init(.macos_app);
        defer world.deinit();
        try expectEqual(swap.Outcome.swapped, swap.applyPending(world.options("1.1.0")).outcome);
        _ = (try swap.requestGoBack(allocator, io, &world.install)).?;
        world.app_check.refuse = refusal;
        const result = swap.applyPending(world.options("1.2.0"));
        try expectEqual(swap.Outcome.kept_refused, result.outcome);
        var buffer: [64]u8 = undefined;
        try expectEqualStrings("1.2.0", try world.live(&buffer));
        // What the person is told ("so it was deleted") is true, and no Go
        // back is offered that would be refused the same way.
        try expectEqualStrings("", swap.readStatus(allocator, io, &world.install).previous.slice());
        try expect(try swap.requestGoBack(allocator, io, &world.install) == null);
    }
}

test "a Go back whose check could not run keeps the kept app, and says nothing was changed" {
    var world: World = undefined;
    try world.init(.macos_app);
    defer world.deinit();
    try expectEqual(swap.Outcome.swapped, swap.applyPending(world.options("1.1.0")).outcome);
    _ = (try swap.requestGoBack(allocator, io, &world.install)).?;
    world.app_check.refuse = error.ToolsMissing;
    try expectEqual(swap.Outcome.failed, swap.applyPending(world.options("1.2.0")).outcome);
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("1.2.0", try world.live(&buffer));
    try expectEqualStrings("1.1.0", swap.readStatus(allocator, io, &world.install).previous.slice());
    // Asked again once the check can run, it goes back.
    _ = (try swap.requestGoBack(allocator, io, &world.install)).?;
    world.app_check.refuse = null;
    try expectEqual(swap.Outcome.went_back, swap.applyPending(world.options("1.2.0")).outcome);
    try expectEqualStrings("1.1.0", try world.live(&buffer));
}

test "a file changed anywhere in the kept version stops Go back" {
    for ([_]Kind{ .windows_folder, .linux_folder, .macos_app }) |kind| {
        var world: World = undefined;
        try world.init(kind);
        defer world.deinit();
        try expectEqual(swap.Outcome.swapped, swap.applyPending(world.options("1.1.0")).outcome);
        const previous = try world.install.sidePath(allocator, engine.previous_dir_name);
        defer allocator.free(previous);
        const other = if (kind == .macos_app)
            try std.fs.path.join(allocator, &.{ previous, world.install.entry_name, "Contents", "Info.plist" })
        else
            try pathIn(previous, engine.licence_names[0]);
        defer allocator.free(other);
        try testing_support.writeFile(other, "changed by someone else");
        _ = (try swap.requestGoBack(allocator, io, &world.install)).?;
        const result = swap.applyPending(world.options("1.2.0"));
        if (result.outcome != .kept_refused) {
            std.debug.print("{s}: Go back over a changed kept version ended {s}\n", .{ @tagName(kind), @tagName(result.outcome) });
            return error.TestUnexpectedResult;
        }
        var buffer: [64]u8 = undefined;
        try expectEqualStrings("1.2.0", try world.live(&buffer));
    }
}

// ─── The MSI's hand-over, going back ─────────────────────────────────────────

test "an MSI update handed over again and again while another zigame stays open gives up and opens the editor" {
    var world: World = undefined;
    try world.init(.windows_msi);
    defer world.deinit();
    var handed: u32 = 0;
    while (handed < swap.max_handoffs) : (handed += 1) {
        try expectEqual(swap.Outcome.msi_handoff, swap.applyPending(world.options("1.1.0")).outcome);
    }
    const result = swap.applyPending(world.options("1.1.0"));
    try expectEqual(swap.Outcome.msi_gave_up, result.outcome);
    try expect(std.mem.indexOf(u8, result.outcome.describe(), "open") != null);
    try expect(!world.has(engine.pending_name));
    try expectEqual(swap.Outcome.nothing, swap.applyPending(world.options("1.1.0")).outcome);
}

test "a Go back the person asked for is not undone by the automatic download" {
    var world: World = undefined;
    try world.init(.linux_folder);
    defer world.deinit();
    try expectEqual(swap.Outcome.swapped, swap.applyPending(world.options("1.1.0")).outcome);
    _ = (try swap.requestGoBack(allocator, io, &world.install)).?;
    try expectEqual(swap.Outcome.went_back, swap.applyPending(world.options("1.2.0")).outcome);
    const status = swap.readStatus(allocator, io, &world.install);
    try expectEqualStrings("1.2.0", status.went_back_from.slice());
    // The person chose it: no "did not start" line.
    try expect(status.went_back_shown);
}

test "a version gone back to starts on trial too, so one that fails twice goes back again" {
    var world: World = undefined;
    try world.init(.linux_folder);
    defer world.deinit();
    try expectEqual(swap.Outcome.swapped, swap.applyPending(world.options("1.1.0")).outcome);
    // 1.2.0 did not start twice: back to 1.1.0 by itself.
    try expectEqual(swap.Outcome.went_back, swap.goBackAfterFailedStarts(world.options("1.2.0")).outcome);
    // The person goes back to 1.2.0 anyway: it is on trial again.
    _ = (try swap.requestGoBack(allocator, io, &world.install)).?;
    try expectEqual(swap.Outcome.went_back, swap.applyPending(world.options("1.1.0")).outcome);
    var trial = engine.readMarker(engine.Trial, allocator, io, &world.install, engine.trial_name) orelse return error.NoTrial;
    defer trial.deinit();
    try expectEqualStrings("1.2.0", trial.value.version);
}

// ─── Counting starts, the restart ────────────────────────────────────────────

test "the start a swap makes is counted before the new program runs, and that program does not count it again" {
    var world: World = undefined;
    try world.init(.linux_folder);
    defer world.deinit();
    var recorder: run.Recorder = .{};
    run.recorder = &recorder;
    defer run.recorder = null;
    const found: engine.Found = .{ .install = try world.install.clone(allocator) };
    var edge: run.Edge = .{ .allocator = allocator, .io = io, .found = found, .current_version = "1.1.0", .public_key = &world.public, .app_check = world.app_check.check() };
    defer edge.deinit();
    try expectEqual(run.Before.relaunch, edge.begin());
    _ = edge.relaunch(&.{ "zigame", "game" });
    try expectEqualStrings("1.2.0", recorder.launchVersion());
    {
        var trial = engine.readMarker(engine.Trial, allocator, io, &world.install, engine.trial_name) orelse return error.NoTrial;
        defer trial.deinit();
        try expectEqual(@as(u32, 1), trial.value.starts);
    }
    // The new program's own start: already counted.
    var counted: run.Edge = .{ .allocator = allocator, .io = io, .found = .{ .install = try world.install.clone(allocator) }, .current_version = "1.2.0", .launch_counted = true, .public_key = &world.public };
    defer counted.deinit();
    try expectEqual(run.Before.run, counted.begin());
    {
        var trial = engine.readMarker(engine.Trial, allocator, io, &world.install, engine.trial_name) orelse return error.NoTrial;
        defer trial.deinit();
        try expectEqual(@as(u32, 1), trial.value.starts);
    }
}

test "Update and restart opens the same project again and never repeats a scripted turn" {
    var world: World = undefined;
    try world.init(.linux_folder);
    defer world.deinit();
    var recorder: run.Recorder = .{};
    run.recorder = &recorder;
    defer run.recorder = null;
    run.restart.clear();
    defer run.restart.clear();
    var edge: run.Edge = .{ .allocator = allocator, .io = io, .found = .{ .install = try world.install.clone(allocator) }, .current_version = "1.1.0", .public_key = &world.public, .project_dir = "/projects/game" };
    defer edge.deinit();
    run.restart.request();
    _ = edge.end();
    try expectEqual(@as(usize, 1), recorder.count);
    const expected = try std.mem.join(allocator, "\n", &.{ world.install.launch, "/projects/game" });
    defer allocator.free(expected);
    try expectEqualStrings(expected, recorder.argv());
}

// ─── Two processes at once ───────────────────────────────────────────────────

fn releaseLater(gate: *std.Io.File, in_use: *std.Io.File) void {
    std.Io.sleep(io, .fromMilliseconds(300), .awake) catch {};
    in_use.close(io);
    gate.close(io);
}

test "an editor's start waits for a swap under way instead of opening without its lock" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const found: engine.Found = .{ .install = try testing_support.installed(&sandbox, .linux_folder, "1.1.0") };
    var edge: run.Edge = .{ .allocator = allocator, .io = io, .found = found, .current_version = "1.1.0" };
    defer edge.deinit();
    const work = edge.install().?.work;
    // Another process is swapping: it holds the gate and the in-use lock.
    var gate = try engine.waitLock(allocator, io, work, engine.gate_lock_name, .exclusive);
    var in_use = (try engine.takeLock(allocator, io, work, engine.in_use_lock_name, .exclusive)).?;
    const thread = try std.Thread.spawn(.{}, releaseLater, .{ &gate, &in_use });
    const before = edge.begin();
    thread.join();
    try expectEqual(run.Before.run, before);
    try expect(edge.lock != null);
    // It holds it: no swap can start under it now.
    try expect((try engine.takeLock(allocator, io, work, engine.in_use_lock_name, .exclusive)) == null);
}

test "asking whether other editors are open never lets go of this editor's own lock" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const found: engine.Found = .{ .install = try testing_support.installed(&sandbox, .linux_folder, "1.1.0") };
    var edge: run.Edge = .{ .allocator = allocator, .io = io, .found = found, .current_version = "1.1.0" };
    defer edge.deinit();
    try expectEqual(run.Before.run, edge.begin());
    const held = edge.lock orelse return error.TestUnexpectedResult;
    // The lock file's name now names a folder: a lock let go to look could
    // never be taken again, and the editor would run without one.
    const path = try pathIn(edge.install().?.work, engine.in_use_lock_name);
    defer allocator.free(path);
    try Dir.cwd().deleteFile(io, path);
    try Dir.cwd().createDirPath(io, path);
    try expect(!edge.othersOpen());
    const still = edge.lock orelse return error.TestUnexpectedResult;
    try expectEqual(held.handle, still.handle);
}

// ─── An old list, a hostile archive ──────────────────────────────────────────

test "an update list past its expiry date is refused, however well signed" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_folder, "1.1.0");
    defer install.deinit(allocator);
    const public = try testing_support.testPublic(7);
    var net: FakeNet = .{};
    defer net.deinit();
    try testing_support.serveRelease(&net, &sandbox, .linux_folder, "1.2.0", .{ .expires = 1_700_000_000 });
    const staged = engine.stage(.{
        .allocator = allocator,
        .io = io,
        .fetcher = net.fetcher(),
        .install = &install,
        .public_key = &public,
        .current_version = "1.1.0",
        .manifest_url = testing_support.list_url,
        .now_seconds = 1_800_000_000,
    });
    try expectEqual(engine.Outcome.expired, staged.outcome);
    try expect(!net.askedFor(net.download_url));
}

test "a zip whose names reach into a file's hidden stream is refused" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .windows_folder, "1.1.0");
    defer install.deinit(allocator);
    var buffer: [128]u8 = undefined;
    const program = testing_support.programBytes(&buffer, .windows_folder, "1.2.0");
    const zip = try testing_support.storedZip(&.{
        .{ .name = "zigame/zigame.exe", .data = program },
        .{ .name = "zigame/LICENSE", .data = "1.2.0" },
        .{ .name = "zigame/THIRD_PARTY_NOTICES.md", .data = "1.2.0" },
        .{ .name = "zigame/zigame.exe:hidden", .data = "not a program" },
    });
    defer allocator.free(zip);
    var net: FakeNet = .{};
    defer net.deinit();
    try testing_support.serveBytes(&net, .windows_folder, zip, .{});
    const public = try testing_support.testPublic(7);
    const staged = engine.stage(.{
        .allocator = allocator,
        .io = io,
        .fetcher = net.fetcher(),
        .install = &install,
        .public_key = &public,
        .current_version = "1.1.0",
        .manifest_url = testing_support.list_url,
    });
    try expectEqual(engine.Outcome.not_a_program, staged.outcome);
    const pending = try install.workPath(allocator, engine.pending_name);
    defer allocator.free(pending);
    try expect(!testing_support.exists(pending));
}

// ─── The MSI helper's msiexec ────────────────────────────────────────────────

const RecordingMsiexec = struct {
    calls: usize = 0,
    program: [512]u8 = undefined,
    program_len: usize = 0,

    fn runner(self: *RecordingMsiexec) msi.Runner {
        return .{ .context = self, .run = runImpl };
    }

    fn runImpl(context: ?*anyopaque, _: std.mem.Allocator, _: std.Io, argv: []const []const u8) anyerror!u32 {
        const self: *RecordingMsiexec = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        @memcpy(self.program[0..argv[0].len], argv[0]);
        self.program_len = argv[0].len;
        return 0;
    }
};

test "the helper finds msiexec in the system's own folder, whatever SystemRoot says" {
    var world: World = undefined;
    try world.init(.windows_msi);
    defer world.deinit();
    var environ: std.process.Environ.Map = .init(allocator);
    defer environ.deinit();
    const home = try world.sandbox.join(&.{"home"});
    defer allocator.free(home);
    const local = try world.sandbox.join(&.{"local"});
    defer allocator.free(local);
    try environ.put("HOME", home);
    try environ.put("LOCALAPPDATA", local);
    try environ.put("SystemRoot", "D:\\Elsewhere");
    var fake: RecordingMsiexec = .{};
    const outcome = run.finishMsi(.{
        .allocator = allocator,
        .io = io,
        .folder = world.install.parent,
        .start_after = false,
        .environ = &environ,
        .runner = fake.runner(),
        .public_key = &world.public,
        .wait_ms = 0,
    });
    try expectEqual(msi.Outcome.installed, outcome);
    try expectEqual(@as(usize, 1), fake.calls);
    const program = fake.program[0..fake.program_len];
    try expect(!std.mem.startsWith(u8, program, "D:\\Elsewhere"));
    try expect(std.ascii.endsWithIgnoreCase(program, "\\System32\\msiexec.exe"));
}
