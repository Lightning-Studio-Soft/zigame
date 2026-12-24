//! **A take of an upgrade is all or nothing**, whatever stops it and when: the
//! project's files, git's index and the try's note say the same afterwards, and
//! what is put back is said (`upgrade_ops_end.zig`). What another program does
//! meanwhile is a git hook here, which runs at one place every time.
const std = @import("std");
const api = @import("api.zig");
const Session = @import("ops.zig").Session;
const upgrade_ops = @import("upgrade_ops.zig");
const common = @import("upgrade_ops_tests.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Bench = common.Bench;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectSays = common.expectSays;
const write = common.write;
const read = common.read;

/// What a take of the try `tried` leaves behind writes.
const every = [_][]const u8{ "fixed.txt", "project.json", "scripts/kept.lua" };

/// A try that reported, with a file added and a file changed in its copy.
fn tried(arena: Allocator, bench: *Bench) !void {
    try bench.init(.{ .git = true });
    errdefer bench.deinit();
    try write(arena, bench.root, "scripts/kept.lua", "-- before\n");
    try bench.checkpoint();
    allocator.free(try bench.tryAndWait(.{}));
    try write(arena, try bench.copy(), "fixed.txt", "the jump is higher\n");
    try write(arena, try bench.copy(), "scripts/kept.lua", "-- after\n");
}

/// The answer to `action`, in `arena`.
fn ask(arena: Allocator, bench: *Bench, action: @FieldType(api.UpgradeRequest, "action")) ![]const u8 {
    const said = try bench.call(.{ .action = action });
    defer allocator.free(said);
    return arena.dupe(u8, said);
}

fn expectSilent(text: []const u8, unwanted: []const u8) !void {
    if (std.mem.indexOf(u8, text, unwanted) == null) return;
    std.debug.print("\"{s}\" is in:\n{s}\n", .{ unwanted, text });
    return error.Said;
}

/// The project as the upgrade wrote it, `fixed.txt` as somebody changed it since.
fn expectUpgraded(arena: Allocator, bench: *Bench) !void {
    try expectEqualStrings("1.2.0", try bench.engineOnDisk(arena));
    try expectEqualStrings("-- after\n", try read(arena, bench.root, "scripts/kept.lua"));
    try expectEqualStrings("changed since\n", try read(arena, bench.root, "fixed.txt"));
}

/// Let git run `script` wherever it runs its hook `name`, in the project.
fn hook(arena: Allocator, bench: *Bench, name: []const u8, script: []const u8) !void {
    // Windows' git runs them too, and `chmod` keeps nothing from anybody there.
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    // Whatever this computer's git is told of hooks.
    _ = try bench.git(arena, &.{ "config", "core.hooksPath", ".git/hooks" });
    const path = try std.fs.path.join(arena, &.{ ".git/hooks", name });
    try write(arena, bench.root, path, try std.mem.concat(arena, u8, &.{ "#!/bin/sh\n", script, "\n" }));
    try Dir.cwd().setFilePermissions(io, try std.fs.path.join(arena, &.{ bench.root, path }), .executable_file, .{});
}

/// Nobody may write into `folder`, or everybody may again.
fn setWritable(folder: []const u8, writable: bool) void {
    setMode(folder, if (writable) 0o755 else 0o555);
}

fn setMode(path: []const u8, mode: u16) void {
    // Windows has no such modes, and no test that needs them comes this far there.
    if (!std.Io.File.Permissions.has_executable_bit) return;
    Dir.cwd().setFilePermissions(io, path, .fromMode(mode), .{}) catch {};
}

test "upgrade project: an upgrade that is in a checkpoint is never taken back by a later look, whatever was changed since" {
    // zigame's own checkpoint, or the person's of what they found.
    for ([_][]const u8{ "upgrade: 1.0.0 → 1.2.0", "everything as it is" }) |message| {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var bench: Bench = .{};
        try tried(arena, &bench);
        defer bench.deinit();
        // zigame ended before it deleted its note.
        try common.cutShort(arena, &bench, &every);
        try bench.session.project.reloadManifest(allocator);
        _ = try bench.git(arena, &.{ "add", "-A" });
        _ = try bench.git(arena, &.{ "commit", "-q", "-m", message });
        try write(arena, bench.root, "fixed.txt", "changed since\n");

        const said = try ask(arena, &bench, .report);
        try expectUpgraded(arena, &bench);
        try expectSays(said, "\"state\": \"taken\"");
        try expectSilent(said, "put_back");
        try expectSays(try ask(arena, &bench, .report), "\"state\": \"none\"");
    }
}

test "upgrade project: what somebody made a checkpoint of since stays, the rest of a take that was cut short is put back, and both are named" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try tried(arena, &bench);
    defer bench.deinit();
    try common.cutShort(arena, &bench, every[0..2]);
    _ = try bench.git(arena, &.{ "add", "fixed.txt" });
    _ = try bench.git(arena, &.{ "commit", "-q", "-m", "a jump", "--", "fixed.txt" });

    const said = try ask(arena, &bench, .report);
    try expectSays(said, "\"state\": \"reported\"");
    try expectSays(said, "Put back as before the upgrade: project.json.");
    try expectSays(said, "In a checkpoint made since, so left as it is: fixed.txt.");
    try expectEqualStrings("1.0.0", try bench.engineOnDisk(arena));
    try expectEqualStrings("the jump is higher\n", try read(arena, bench.root, "fixed.txt"));
    try expectEqualStrings("", try bench.git(arena, &.{ "status", "--porcelain" }));
    // Said once: nothing is put back twice.
    try expectSilent(try ask(arena, &bench, .report), "put_back");
}

test "upgrade project: a history made anew since is asked too before anything is put back" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // zigame ended after none of the files, some and all.
    for (0..every.len + 1) |count| {
        var bench: Bench = .{};
        try tried(arena, &bench);
        defer bench.deinit();
        try common.cutShort(arena, &bench, every[0..count]);
        try bench.session.project.reloadManifest(allocator);
        try newHistory(arena, &bench);
        const said = try ask(arena, &bench, .report);
        try expectSays(said, if (count == every.len) "\"state\": \"taken\"" else "\"state\": \"reported\"");
        if (count == 0 or count == every.len) try expectSilent(said, "put_back") else {
            const stays = try std.mem.join(arena, ", ", every[0..count]);
            try expectSays(said, try std.fmt.allocPrint(arena, "In a checkpoint made since, so left as it is: {s}.", .{stays}));
        }
        try expectEqualStrings("", try bench.git(arena, &.{ "status", "--porcelain" }));
    }
    // And one of them changed again after that.
    var bench: Bench = .{};
    try tried(arena, &bench);
    defer bench.deinit();
    try common.cutShort(arena, &bench, &every);
    try newHistory(arena, &bench);
    try write(arena, bench.root, "fixed.txt", "changed since\n");
    try expectSays(try ask(arena, &bench, .report), "In a checkpoint made since, so left as it is: project.json, scripts/kept.lua.");
    try expectUpgraded(arena, &bench);
}

/// The project's history begun anew, with everything as it is now.
fn newHistory(arena: Allocator, bench: *Bench) !void {
    try Dir.cwd().deleteTree(io, try std.fs.path.join(arena, &.{ bench.root, ".git" }));
    _ = try bench.git(arena, &.{ "init", "-q" });
    _ = try bench.git(arena, &.{ "add", "-A" });
    _ = try bench.git(arena, &.{ "commit", "-q", "-m", "a new start" });
}

test "upgrade project: with no history left at all, a take that was cut short is put back" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try tried(arena, &bench);
    defer bench.deinit();
    try common.cutShort(arena, &bench, &every);
    try Dir.cwd().deleteTree(io, try std.fs.path.join(arena, &.{ bench.root, ".git" }));
    try expectSays(try ask(arena, &bench, .report), "Put back as before the upgrade: fixed.txt, project.json, scripts/kept.lua.");
    try expectEqualStrings("1.0.0", try bench.engineOnDisk(arena));
    // Undo needs one, and the answer says how to get it.
    const refused = try ask(arena, &bench, .take);
    try expectSays(refused, "\"state\": \"refused\"");
    try expectSays(refused, "begin one with `zigame start-history ");
    const begun = try bench.session.ops().startHistory(allocator);
    defer Session.freeCheckpointResult(allocator, begun);
    try expect(begun.commit.len > 0);
    try expectSays(try ask(arena, &bench, .take), "\"state\": \"taken\"");
    try expectEqualStrings("1.2.0", try bench.engineOnDisk(arena));
    const undone = try bench.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undone);
    try expectEqualStrings("1.0.0", try bench.engineOnDisk(arena));
}

test "upgrade project: a file that cannot be put back yet is named, and so are those that were" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try tried(arena, &bench);
    defer bench.deinit();
    const was = try common.filesOf(arena, &bench);
    try common.cutShort(arena, &bench, &every);
    const scripts = try std.fs.path.join(arena, &.{ bench.root, "scripts" });
    setWritable(scripts, false);
    defer setWritable(scripts, true);
    // Nothing is kept from an administrator.
    if (Dir.cwd().access(io, scripts, .{ .write = true })) |_| return error.SkipZigTest else |_| {}
    const stuck = try ask(arena, &bench, .report);
    try expectSays(stuck, "\"state\": \"refused\"");
    try expectSays(stuck, "scripts/kept.lua could not be put back as it was before the upgrade. Put back as before the upgrade: fixed.txt, project.json.");
    try expectEqualStrings("1.0.0", try bench.engineOnDisk(arena));
    setWritable(scripts, true);
    const said = try ask(arena, &bench, .report);
    try expectSays(said, "\"state\": \"reported\"");
    try expectSays(said, "Put back as before the upgrade: scripts/kept.lua.");
    try common.expectAsItWas(arena, &bench, was);
}

test "upgrade project: a file that nobody can read just now is not written over when a take that was cut short is put back" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try tried(arena, &bench);
    defer bench.deinit();
    try common.cutShort(arena, &bench, &every);
    try write(arena, bench.root, "fixed.txt", "changed since\n");
    const fixed = try std.fs.path.join(arena, &.{ bench.root, "fixed.txt" });
    setMode(fixed, 0);
    defer setMode(fixed, 0o644);
    // Nothing is kept from an administrator.
    if (Dir.cwd().access(io, fixed, .{ .read = true })) |_| return error.SkipZigTest else |_| {}
    try expectSays(try ask(arena, &bench, .report), "fixed.txt could not be put back as it was before the upgrade. Put back as before the upgrade: project.json, scripts/kept.lua.");
    setMode(fixed, 0o644);
    try expectSays(try ask(arena, &bench, .report), "Changed since, so left as you have it: fixed.txt");
    try expectEqualStrings("changed since\n", try read(arena, bench.root, "fixed.txt"));
}

test "upgrade project: taken while another program keeps the try's folder, it stays taken, and a later look touches nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try tried(arena, &bench);
    defer bench.deinit();
    const folder = upgrade_ops.tryFolder(bench.session, arena).?;
    try hook(arena, &bench, "post-commit", try std.fmt.allocPrint(arena, "chmod 555 '{s}'", .{folder}));
    defer setWritable(folder, true);
    try expectSays(try ask(arena, &bench, .take), "\"state\": \"taken\"");
    try expect(upgrade_ops.readState(arena, io, folder) != null);
    try write(arena, bench.root, "fixed.txt", "changed since\n");
    try expectSays(try ask(arena, &bench, .report), "\"state\": \"taken\"");
    try expectUpgraded(arena, &bench);
    // Closed there, the next look deletes it.
    setWritable(folder, true);
    try expectSays(try ask(arena, &bench, .report), "\"state\": \"taken\"");
    try expectSays(try ask(arena, &bench, .report), "\"state\": \"none\"");
    try expectUpgraded(arena, &bench);
}

test "upgrade project: another git at the index for a moment, just when the checkpoint is made, is waited for" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try tried(arena, &bench);
    defer bench.deinit();
    // Right after `git add` wrote it.
    try hook(arena, &bench, "post-index-change",
        \\[ -e .git/once ] && exit 0
        \\: > .git/once
        \\: > .git/index.lock
        \\(sleep 0.15; rm -f .git/index.lock) < /dev/null > /dev/null 2>&1 &
    );
    const was = try common.filesOf(arena, &bench);
    try common.expectTaken(arena, &bench, "fixed.txt\nproject.json\nscripts/kept.lua", was);
}

test "upgrade project: while another git keeps the index, nothing is put back under it: files, index and note say the same, then and after" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try tried(arena, &bench);
    defer bench.deinit();
    const was = try common.filesOf(arena, &bench);
    try hook(arena, &bench, "post-index-change",
        \\[ -e .git/once ] && exit 0
        \\: > .git/once
        \\: > .git/index.lock
    );
    const refused = try ask(arena, &bench, .take);
    try expectSays(refused, "\"state\": \"refused\"");
    try expectSays(refused, "git's index has the upgrade still, so nothing is put back yet");
    try expectSays(refused, "index.lock");
    try expectSilent(refused, "The project is as it was");
    const staged = "fixed.txt\nproject.json\nscripts/kept.lua";
    try expectEqualStrings(staged, try bench.git(arena, &.{ "diff", "--cached", "--name-only" }));
    try expectEqualStrings("1.2.0", try bench.engineOnDisk(arena));
    try expectEqualStrings("-- after\n", try read(arena, bench.root, "scripts/kept.lua"));
    try expectEqual(3, upgrade_ops.readState(arena, io, upgrade_ops.tryFolder(bench.session, arena).?).?.taking.len);
    // A look meanwhile says so too, and changes nothing.
    try expectSays(try ask(arena, &bench, .report), "taking the upgrade was cut short, and git's index has the upgrade still");
    try expectEqualStrings(staged, try bench.git(arena, &.{ "diff", "--cached", "--name-only" }));

    try Dir.cwd().deleteFile(io, try std.fs.path.join(arena, &.{ bench.root, ".git/index.lock" }));
    const said = try ask(arena, &bench, .report);
    try expectSays(said, "\"state\": \"reported\"");
    try expectSays(said, "Put back as before the upgrade: fixed.txt, project.json, scripts/kept.lua.");
    try common.expectAsItWas(arena, &bench, was);
    try common.expectTaken(arena, &bench, staged, was);
}

test "upgrade project: the try's folder taking no file midway stops nothing, and a take that git refuses then is put back all the same" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try tried(arena, &bench);
    defer bench.deinit();
    const was = try common.filesOf(arena, &bench);
    const folder = upgrade_ops.tryFolder(bench.session, arena).?;
    try hook(arena, &bench, "post-index-change", try std.fmt.allocPrint(arena, "chmod 555 '{s}'", .{folder}));
    defer setWritable(folder, true);
    // Git takes the files and then not the checkpoint: a signature it cannot make.
    _ = try bench.git(arena, &.{ "config", "commit.gpgSign", "true" });
    _ = try bench.git(arena, &.{ "config", "gpg.program", "no-such-program" });
    const refused = try ask(arena, &bench, .take);
    try expectSays(refused, "no-such-program");
    try expectSays(refused, "The project is as it was");
    try common.expectAsItWas(arena, &bench, was);
    _ = try bench.git(arena, &.{ "config", "--unset", "commit.gpgSign" });
    setWritable(folder, true);
    // The note could not be cleared then; now it is, and there is nothing to say of it.
    try expectSilent(try ask(arena, &bench, .report), "put_back");
    try expectEqual(0, upgrade_ops.readState(arena, io, folder).?.taking.len);

    try expectSays(try ask(arena, &bench, .take), "\"state\": \"taken\"");
    try expectEqualStrings("fixed.txt\nproject.json\nscripts/kept.lua", try bench.git(arena, &.{ "show", "--format=", "--name-only", "HEAD" }));
    try expectEqualStrings("", try bench.git(arena, &.{ "status", "--porcelain" }));
}
