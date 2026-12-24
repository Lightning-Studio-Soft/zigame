//! Tests for the swap (`update_engine_swap.zig`): putting a staged zigame in
//! place, keeping the previous one, going back by request and by itself, and
//! what a second window, a changed file, a failed step or a crash at any step
//! leaves. Every install is a temp folder; nothing runs.
const std = @import("std");
const engine = @import("update_engine.zig");
const swap = @import("update_engine_swap.zig");
const testing_support = @import("update_engine_testing.zig");
const sign = @import("manifest_sign.zig");

const Kind = engine.Kind;
const Sandbox = testing_support.Sandbox;
const FakeNet = testing_support.FakeNet;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// An install of `kind` running 1.1.0, with 1.2.0 (or `initWith`'s version)
/// staged.
const World = struct {
    sandbox: Sandbox,
    install: engine.Install,
    /// The key the list was signed with, and macOS's codesign, faked.
    public: sign.PublicText,
    app_check: testing_support.FakeAppCheck = .{},

    fn init(kind: Kind) !World {
        return initWith(kind, "1.2.0");
    }

    fn initWith(kind: Kind, version: []const u8) !World {
        var sandbox = try Sandbox.init();
        errdefer sandbox.deinit();
        var install = try testing_support.installed(&sandbox, kind, "1.1.0");
        errdefer install.deinit(allocator);
        var net: FakeNet = .{};
        defer net.deinit();
        try testing_support.serveRelease(&net, &sandbox, kind, version, .{ .version = version });
        var app_check: testing_support.FakeAppCheck = .{};
        const public = try testing_support.testPublic(7);
        const staged = engine.stage(.{
            .allocator = allocator,
            .io = io,
            .fetcher = net.fetcher(),
            .install = &install,
            .public_key = &public,
            .current_version = "1.1.0",
            .manifest_url = testing_support.list_url,
            .app_check = app_check.check(),
        });
        try expectEqual(engine.Outcome.staged, staged.outcome);
        return .{ .sandbox = sandbox, .install = install, .public = public };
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

    /// The version every entry in place says it is, or "mixed".
    fn live(self: *const World, buffer: []u8) ![]const u8 {
        return labelOfSet(&self.install, self.install.parent, buffer);
    }

    fn kept(self: *const World, buffer: []u8) ![]const u8 {
        const previous = try self.install.sidePath(allocator, engine.previous_dir_name);
        defer allocator.free(previous);
        return labelOfSet(&self.install, previous, buffer);
    }

    /// `<work>/<name>` exists.
    fn has(self: *const World, name: []const u8) bool {
        const path = self.install.workPath(allocator, name) catch return false;
        defer allocator.free(path);
        return testing_support.exists(path);
    }

    /// `<side>/<name>` (beside the install) exists.
    fn hasSide(self: *const World, name: []const u8) bool {
        const path = self.install.sidePath(allocator, name) catch return false;
        defer allocator.free(path);
        return testing_support.exists(path);
    }

    fn deinit(self: *World) void {
        self.install.deinit(allocator);
        self.sandbox.deinit();
    }
};

/// The one version every entry of an install in `folder` holds, "mixed" when
/// they differ, "missing" when one is not there.
fn labelOfSet(install: *const engine.Install, folder: []const u8, buffer: []u8) ![]const u8 {
    const program = try testing_support.labelOf(install, folder);
    defer allocator.free(program);
    if (program.len == 0) return "missing";
    if (install.kind == .windows_folder or install.kind == .linux_folder or install.kind == .windows_msi) {
        for (engine.licence_names) |name| {
            const path = try std.fs.path.join(allocator, &.{ folder, name });
            defer allocator.free(path);
            const text = testing_support.readFile(path) orelse return "missing";
            defer allocator.free(text);
            if (!std.mem.eql(u8, text, program)) return "mixed";
        }
    }
    if (install.kind == .macos_app) {
        const plist = try std.fs.path.join(allocator, &.{ folder, install.entry_name, "Contents", "Info.plist" });
        defer allocator.free(plist);
        const text = testing_support.readFile(plist) orelse return "missing";
        defer allocator.free(text);
        if (!std.mem.eql(u8, text, program)) return "mixed";
    }
    @memcpy(buffer[0..program.len], program);
    return buffer[0..program.len];
}

const swappable = [_]Kind{ .windows_folder, .linux_folder, .macos_app, .linux_appimage };

test "the staged version goes in, the installed one is kept, and the new one starts on trial" {
    for (swappable) |kind| {
        var world = try World.init(kind);
        defer world.deinit();
        const result = swap.applyPending(world.options("1.1.0"));
        try expectEqual(swap.Outcome.swapped, result.outcome);
        try expectEqualStrings("1.2.0", result.version.slice());
        try expectEqualStrings("1.1.0", result.from.slice());
        var buffer: [64]u8 = undefined;
        try expectEqualStrings("1.2.0", try world.live(&buffer));
        try expectEqualStrings("1.1.0", try world.kept(&buffer));
        try expect(!world.has(engine.pending_name));
        try expect(!world.has(engine.staged_dir_name));
        try expect(!world.has(swap.journal_name));
        try expect(!world.hasSide(swap.outgoing_dir_name));
        const status = swap.readStatus(allocator, io, &world.install);
        try expectEqualStrings("1.1.0", status.previous.slice());
        try expectEqualStrings("", status.pending.slice());
        var trial = engine.readMarker(engine.Trial, allocator, io, &world.install, engine.trial_name).?;
        defer trial.deinit();
        try expectEqualStrings("1.2.0", trial.value.version);
        try expectEqual(@as(u32, 0), trial.value.starts);
    }
}

test "nothing waiting swaps nothing" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_folder, "1.1.0");
    defer install.deinit(allocator);
    const result = swap.applyPending(.{ .allocator = allocator, .io = io, .install = &install, .current_version = "1.1.0" });
    try expectEqual(swap.Outcome.nothing, result.outcome);
    // Nothing was made beside the install.
    try expect(!testing_support.exists(install.side));
}

test "with another editor of this install open, the swap waits and changes nothing" {
    var world = try World.init(.windows_folder);
    defer world.deinit();
    var other_editor = (try engine.takeLock(allocator, io, world.install.work, engine.in_use_lock_name, .shared)).?;
    const result = swap.applyPending(world.options("1.1.0"));
    try expectEqual(swap.Outcome.in_use, result.outcome);
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("1.1.0", try world.live(&buffer));
    try expect(world.has(engine.pending_name));
    // Once it closes, the next start swaps.
    other_editor.close(io);
    try expectEqual(swap.Outcome.swapped, swap.applyPending(world.options("1.1.0")).outcome);
    try expectEqualStrings("1.2.0", try world.live(&buffer));
}

test "a staged download changed after staging is deleted, and the installed one stays" {
    var world = try World.init(.linux_folder);
    defer world.deinit();
    const download = try world.install.stagedPath(allocator, "1.2.0", Kind.linux_folder.assetName());
    defer allocator.free(download);
    try testing_support.writeFile(download, "\x7fELF zigame 6.6.6");
    const result = swap.applyPending(world.options("1.1.0"));
    try expectEqual(swap.Outcome.refused, result.outcome);
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("1.1.0", try world.live(&buffer));
    try expect(!world.has(engine.pending_name));
    try expect(!world.has(engine.staged_dir_name));
}

test "a step that fails puts every entry back, and the next start tries again" {
    for (swappable) |kind| {
        var step: usize = 0;
        while (true) : (step += 1) {
            var world = try World.init(kind);
            defer world.deinit();
            var options = world.options("1.1.0");
            options.fail_at = step;
            const result = swap.applyPending(options);
            var buffer: [64]u8 = undefined;
            if (result.outcome == .swapped) break; // past the last step
            try expectEqual(swap.Outcome.failed, result.outcome);
            const now = try world.live(&buffer);
            if (std.mem.eql(u8, now, "1.2.0")) {
                // Failed while committing: the swap is in, its paperwork is
                // finished at the next start.
                try expect(world.has(swap.journal_name));
            } else {
                try expectEqualStrings("1.1.0", now);
                try expect(!world.has(swap.journal_name));
                try expect(!world.hasSide(swap.outgoing_dir_name));
            }
            try expect(world.has(engine.pending_name) or std.mem.eql(u8, now, "1.2.0"));
            const again = swap.applyPending(world.options("1.1.0"));
            try expect(again.outcome == .swapped or again.outcome == .nothing);
            try expectEqualStrings("1.2.0", try world.live(&buffer));
            try expectEqualStrings("1.1.0", try world.kept(&buffer));
            try expect(!world.has(swap.journal_name));
        }
        try expect(step > 4);
    }
}

test "a crash at any step of the swap leaves a version that starts, and the next start finishes the job" {
    for (swappable) |kind| {
        var step: usize = 0;
        while (true) : (step += 1) {
            var world = try World.init(kind);
            defer world.deinit();
            var options = world.options("1.1.0");
            options.crash_at = step;
            const result = swap.applyPending(options);
            var buffer: [64]u8 = undefined;
            if (result.outcome == .swapped) break; // past the last step
            try expectEqual(swap.Outcome.failed, result.outcome);
            // The next start first puts back (or finishes) what was cut short.
            const recovered = swap.recoverInterrupted(world.options("1.1.0"));
            try expectEqual(swap.Outcome.nothing, recovered.outcome);
            const now = try world.live(&buffer);
            try expect(std.mem.eql(u8, now, "1.1.0") or std.mem.eql(u8, now, "1.2.0"));
            try expect(!world.has(swap.journal_name));
            // Then swaps, if anything still waits.
            const again = swap.applyPending(world.options(now));
            try expect(again.outcome == .swapped or again.outcome == .nothing);
            try expectEqualStrings("1.2.0", try world.live(&buffer));
            try expectEqualStrings("1.1.0", try world.kept(&buffer));
            try expect(!world.hasSide(swap.outgoing_dir_name));
        }
        try expect(step > 4);
    }
}

test "a full disk at the swap keeps the download for the next start" {
    for (swappable) |kind| {
        var fits: usize = 0;
        while (true) : (fits += 1) {
            errdefer std.debug.print("{s}, full after {d} writes\n", .{ @tagName(kind), fits });
            var world = try World.init(kind);
            defer world.deinit();
            var disk: testing_support.FullDisk = .{};
            var options = world.options("1.1.0");
            options.io = disk.set(fits);
            const result = swap.applyPending(options);
            if (!testing_support.FullDisk.was_full) {
                try expectEqual(swap.Outcome.swapped, result.outcome);
                break;
            }
            // Never "no longer what was signed", which deletes it.
            try expect(result.outcome != .refused);
            const again = swap.applyPending(world.options("1.1.0"));
            try expect(again.outcome == .swapped or again.outcome == .nothing);
            var buffer: [64]u8 = undefined;
            try expectEqualStrings("1.2.0", try world.live(&buffer));
        }
        try expect(fits >= 1);
    }
}

test "a swap cut short twice is not tried a third time" {
    var world = try World.init(.linux_folder);
    defer world.deinit();
    for (0..2) |_| {
        var options = world.options("1.1.0");
        options.crash_at = 1;
        try expectEqual(swap.Outcome.failed, swap.applyPending(options).outcome);
    }
    const third = swap.applyPending(world.options("1.1.0"));
    try expectEqual(swap.Outcome.failed, third.outcome);
    try expect(third.recovered);
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("1.1.0", try world.live(&buffer));
    try expect(!world.has(engine.pending_name));
    try expect(!world.has(engine.staged_dir_name));
}

test "going back puts the previous version in place, keeps the newer one, and the person's choice starts on trial" {
    for (swappable) |kind| {
        var world = try World.init(kind);
        defer world.deinit();
        try expectEqual(swap.Outcome.swapped, swap.applyPending(world.options("1.1.0")).outcome);
        const to = (try swap.requestGoBack(allocator, io, &world.install)).?;
        try expectEqualStrings("1.1.0", to.slice());
        const status = swap.readStatus(allocator, io, &world.install);
        try expect(status.pending_back);
        const result = swap.applyPending(world.options("1.2.0"));
        try expectEqual(swap.Outcome.went_back, result.outcome);
        var buffer: [64]u8 = undefined;
        try expectEqualStrings("1.1.0", try world.live(&buffer));
        try expectEqualStrings("1.2.0", try world.kept(&buffer));
        const after = swap.readStatus(allocator, io, &world.install);
        try expectEqualStrings("1.2.0", after.previous.slice());
        // Remembered, so the automatic download leaves 1.2.0 alone; nothing
        // to say about it.
        try expectEqualStrings("1.2.0", after.went_back_from.slice());
        try expect(after.went_back_shown);
        // A version the person chose may fail to start like any other.
        var trial = engine.readMarker(engine.Trial, allocator, io, &world.install, engine.trial_name).?;
        defer trial.deinit();
        try expectEqualStrings("1.1.0", trial.value.version);
    }
}

test "with no previous version kept, there is nothing to go back to" {
    var world = try World.init(.linux_folder);
    defer world.deinit();
    try expect((try swap.requestGoBack(allocator, io, &world.install)) == null);
}

test "a new version that ends early twice goes back by itself on the next start, and says so" {
    var world = try World.init(.windows_folder);
    defer world.deinit();
    try expectEqual(swap.Outcome.swapped, swap.applyPending(world.options("1.1.0")).outcome);
    // Two starts that never lasted.
    try expectEqual(swap.StartVerdict.on_trial, swap.noteStart(allocator, io, &world.install, "1.2.0", false));
    try expectEqual(swap.StartVerdict.on_trial, swap.noteStart(allocator, io, &world.install, "1.2.0", false));
    try expectEqual(swap.StartVerdict.go_back, swap.noteStart(allocator, io, &world.install, "1.2.0", false));
    var options = world.options("1.2.0");
    options.lock_held = true;
    const result = swap.goBackAfterFailedStarts(options);
    try expectEqual(swap.Outcome.went_back, result.outcome);
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("1.1.0", try world.live(&buffer));
    const status = swap.readStatus(allocator, io, &world.install);
    try expectEqualStrings("1.2.0", status.went_back_from.slice());
    try expectEqualStrings("1.1.0", status.went_back_to.slice());
    try expect(!status.went_back_shown);
    swap.markWentBackShown(allocator, io, &world.install);
    try expect(swap.readStatus(allocator, io, &world.install).went_back_shown);
    // The old version's starts are not on trial.
    try expectEqual(swap.StartVerdict.normal, swap.noteStart(allocator, io, &world.install, "1.1.0", false));
}

test "a start that lasts ends the trial" {
    var world = try World.init(.linux_appimage);
    defer world.deinit();
    try expectEqual(swap.Outcome.swapped, swap.applyPending(world.options("1.1.0")).outcome);
    try expectEqual(swap.StartVerdict.on_trial, swap.noteStart(allocator, io, &world.install, "1.2.0", false));
    swap.confirmStart(allocator, io, &world.install, "1.2.0");
    try expect(!world.has(engine.trial_name));
    try expectEqual(swap.StartVerdict.normal, swap.noteStart(allocator, io, &world.install, "1.2.0", false));
}

test "a later update clears the went-back note" {
    var world = try World.init(.linux_folder);
    defer world.deinit();
    try engine.writeMarker(allocator, io, &world.install, engine.went_back_name, engine.WentBack{
        .zigame_engine_went_back = engine.format_version,
        .from = "1.1.5",
        .to = "1.1.0",
    });
    try expectEqual(swap.Outcome.swapped, swap.applyPending(world.options("1.1.0")).outcome);
    try expect(!world.has(engine.went_back_name));
}

test "an MSI install hands the update to Windows Installer and swaps no file" {
    var world = try World.init(.windows_msi);
    defer world.deinit();
    const result = swap.applyPending(world.options("1.1.0"));
    try expectEqual(swap.Outcome.msi_handoff, result.outcome);
    try expectEqualStrings("1.2.0", result.version.slice());
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("1.1.0", try world.live(&buffer));
    try expect(world.has(engine.pending_name));
}

test "on the stable channel a staged release candidate is dropped; a full release and a Go back stay" {
    {
        var world = try World.initWith(.linux_folder, "1.2.0-rc.1");
        defer world.deinit();
        try expect(world.has(engine.pending_name));
        try expect(swap.dropPreRelease(allocator, io, &world.install));
        try expect(!world.has(engine.pending_name));
        try expect(!world.has(engine.staged_dir_name));
        // The next start puts nothing in place, and there is nothing left to drop.
        try expectEqual(swap.Outcome.nothing, swap.applyPending(world.options("1.1.0")).outcome);
        try expect(!swap.dropPreRelease(allocator, io, &world.install));
        var buffer: [64]u8 = undefined;
        try expectEqualStrings("1.1.0", try world.live(&buffer));
    }
    {
        var world = try World.init(.linux_folder);
        defer world.deinit();
        try expect(!swap.dropPreRelease(allocator, io, &world.install));
        try expect(world.has(engine.pending_name));
        try expect(world.has(engine.staged_dir_name));
    }
    {
        // The person's Go back to a release candidate is theirs: it stays.
        var world = try World.init(.linux_folder);
        defer world.deinit();
        try engine.writeMarker(allocator, io, &world.install, engine.pending_name, engine.Pending{
            .zigame_engine_update = engine.format_version,
            .version = "1.1.0-rc.2",
            .kind = @tagName(Kind.linux_folder),
            .back = true,
        });
        try expect(!swap.dropPreRelease(allocator, io, &world.install));
        try expect(world.has(engine.pending_name));
    }
}
