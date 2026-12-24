//! The single-file trailer (`single_file.zig`): the digest it carries, the
//! Authenticode signature that may follow it, and the refusals a damaged or
//! truncated download earns. Core tier, no GPU: part of `zig build test`.
const std = @import("std");
const builtin = @import("builtin");
const bundle = @import("bundle.zig");
const launch = @import("launch.zig");
const single_file = @import("single_file.zig");
const folder_walk = @import("../util/folder_walk.zig");
const project_mod = @import("../project/project.zig");
const support = @import("signing_test_support.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

// ─── The digest ──────────────────────────────────────────────────────────────

test "a version 2 tail is the payload's SHA-256, then the trailer every version shares" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const single = try sandbox.buildSingleFile(.{});
    defer allocator.free(single);

    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, single, allocator, .limited(1 << 26));
    defer allocator.free(bytes);
    const trailer_bytes = bytes[bytes.len - single_file.trailer_len ..][0..single_file.trailer_len];
    try expectEqualStrings(single_file.magic, trailer_bytes[0..single_file.magic.len]);
    const trailer = single_file.parseTrailer(trailer_bytes, bytes.len).?;
    try expectEqual(@as(u32, 2), trailer.version);
    try expectEqual(single_file.format_version, trailer.version);
    try expectEqual(@as(u64, support.pe_header_size + support.pe_section_size), trailer.offset);

    // The 32 bytes before the trailer are the payload's own SHA-256.
    var expected: [single_file.digest_len]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes[trailer.offset..][0..trailer.length], &expected, .{});
    const stored = bytes[bytes.len - single_file.tail_len ..][0..single_file.digest_len];
    try expectEqualSlices(&expected, stored);

    // `locate` reads it back with the trailer.
    var payload = try Payload.open(single);
    defer payload.close();
    const located = try single_file.locate(&payload.reader);
    try expectEqualSlices(&expected, &located.payload.digest.?);
}

test "a second start trusts the marker and the trailer's digest, and reads nothing else" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const single = try sandbox.buildSingleFile(.{});
    defer allocator.free(single);
    const games = try sandbox.sub("games");
    defer allocator.free(games);

    var damage: single_file.Damage = undefined;
    var first = (try single_file.launchIn(allocator, io, single, games, &damage)).?;
    defer first.deinit();
    try expect(first.extracted);

    // Damage the payload AFTER it was unpacked: the next start plays the
    // folder it already has (its id comes from the trailer, not a hash of
    // the payload), and never unpacks the damaged bytes over it.
    var payload = try Payload.open(single);
    const trailer = (try single_file.readTrailer(&payload.reader)).?;
    payload.close();
    try flipByte(single, trailer.offset + trailer.length / 2);
    var second = (try single_file.launchIn(allocator, io, single, games, &damage)).?;
    defer second.deinit();
    try expect(!second.extracted);
    try expectEqualStrings(first.dir, second.dir);
}

// ─── Several starts of one file at the same moment ───────────────────────────

/// A first start that a second one comes into, before its `at`-th file is made.
/// The second waits for its turn as long as `unpack_wait_ms` says, and nothing
/// may be deleted under it, as while a virus scanner has a file open.
const Met = struct {
    var vtable: std.Io.VTable = undefined;
    var second_table: std.Io.VTable = undefined;
    var left: usize = 0;
    var single: []const u8 = "";
    var games: []const u8 = "";
    var met = false;
    var said: ?anyerror = null;
    /// Files the first start made shorter while the second one played them.
    var cut_short: usize = 0;
    /// What the second one plays may be written by nobody else.
    var keeps = false;

    fn set(path: []const u8, folder: []const u8, at: usize, second_keeps: bool) std.Io {
        keeps = second_keeps;
        single = path;
        games = folder;
        left = at;
        met = false;
        said = null;
        cut_short = 0;
        vtable = io.vtable.*;
        vtable.dirCreateFile = create;
        return .{ .userdata = io.userdata, .vtable = &vtable };
    }

    fn create(ctx: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
        if (left == 0 and !met) {
            met = true;
            second_table = io.vtable.*;
            second_table.dirDeleteFile = deleteFile;
            var damage: single_file.Damage = undefined;
            if (single_file.launchIn(allocator, .{ .userdata = io.userdata, .vtable = &second_table }, single, games, &damage)) |prepared| {
                var plays = prepared.?;
                plays.deinit();
            } else |err| said = err;
        }
        left -|= 1;
        const before = if (met) sizeOf(dir, path) else 0;
        if (keeps and before > 0) return error.AccessDenied;
        const file = try io.vtable.dirCreateFile(ctx, dir, path, options);
        if (before > 0 and sizeOf(dir, path) < before) cut_short += 1;
        return file;
    }

    fn sizeOf(dir: std.Io.Dir, path: []const u8) u64 {
        return if (dir.statFile(io, path, .{})) |stat| stat.size else |_| 0;
    }

    fn deleteFile(ctx: ?*anyopaque, dir: std.Io.Dir, path: []const u8) std.Io.Dir.DeleteFileError!void {
        _ = dir.statFile(io, path, .{}) catch return io.vtable.dirDeleteFile(ctx, dir, path);
        return error.FileBusy;
    }
};

/// Every file of `whole` is in `other` with the same bytes, and no other is.
fn expectSameFiles(whole: []const u8, other: []const u8) !void {
    var found: [2]usize = @splat(0);
    for ([_][]const u8{ whole, other }, &found) |path, *files| {
        var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(allocator);
        defer folder_walk.end(&walker, io);
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            files.* += 1;
            errdefer std.debug.print("{s}\n", .{entry.path});
            const wanted = try std.fs.path.join(allocator, &.{ whole, entry.path });
            defer allocator.free(wanted);
            const expected = try std.Io.Dir.cwd().readFileAlloc(io, wanted, allocator, .limited(1 << 26));
            defer allocator.free(expected);
            const bytes = try dir.readFileAlloc(io, entry.path, allocator, .limited(1 << 26));
            defer allocator.free(bytes);
            try expect(std.mem.eql(u8, expected, bytes));
        }
    }
    try expectEqual(found[0], found[1]);
}

/// How long a start waits for its turn, for one test.
fn waitFor(milliseconds: u32) u32 {
    defer single_file.unpack_wait_ms = milliseconds;
    return single_file.unpack_wait_ms;
}

test "a start that comes into a slow one plays a whole game, and takes nothing away from it" {
    const usual = waitFor(1);
    defer _ = waitFor(usual);
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const single = try sandbox.buildSingleFile(.{});
    defer allocator.free(single);
    const clean = try sandbox.sub("clean");
    defer allocator.free(clean);
    var damage: single_file.Damage = undefined;
    var alone = (try single_file.launchIn(allocator, io, single, clean, &damage)).?;
    defer alone.deinit();
    for ([_]bool{ false, true }) |keeps| {
        var at: usize = 0;
        while (true) : (at += 1) {
            errdefer std.debug.print("the second start came before file {d} of the first, and keeps its files: {}\n", .{ at, keeps });
            var name: [32]u8 = undefined;
            const games = try sandbox.sub(try std.fmt.bufPrint(&name, "games-{}-{d}", .{ keeps, at }));
            defer allocator.free(games);
            var first = (try single_file.launchIn(allocator, Met.set(single, games, at, keeps), single, games, &damage)).?;
            defer first.deinit();
            if (!Met.met) break;
            try expectEqual(@as(?anyerror, null), Met.said);
            try expectEqual(@as(usize, 0), Met.cut_short);
            try expectSameFiles(alone.dir, first.dir);
        }
        try expect(at > alone.files);
    }
}

/// A first start that begins a second one, on a thread of its own, once it has
/// made some files, and goes on when that one is over or has begun to wait.
const Together = struct {
    var vtable: std.Io.VTable = undefined;
    var left: usize = 0;
    var single: []const u8 = "";
    var games: []const u8 = "";
    var thread: ?std.Thread = null;
    var over: std.atomic.Value(bool) = .init(false);
    var unpacked: anyerror!bool = false;

    fn set(path: []const u8, folder: []const u8) std.Io {
        single = path;
        games = folder;
        left = 8;
        thread = null;
        over = .init(false);
        vtable = io.vtable.*;
        vtable.dirCreateFile = create;
        return .{ .userdata = io.userdata, .vtable = &vtable };
    }

    fn create(ctx: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
        if (left == 0 and thread == null) {
            thread = std.Thread.spawn(.{}, second, .{}) catch null;
            for (0..100) |_| {
                if (over.load(.acquire)) break;
                std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
            }
        }
        left -|= 1;
        return io.vtable.dirCreateFile(ctx, dir, path, options);
    }

    fn second() void {
        defer over.store(true, .release);
        var damage: single_file.Damage = undefined;
        if (single_file.launchIn(allocator, io, single, games, &damage)) |prepared| {
            var plays = prepared.?;
            defer plays.deinit();
            unpacked = plays.extracted;
        } else |err| unpacked = err;
    }
};

test "of two first starts at the same moment one unpacks the game, and the other plays what is there then" {
    const usual = waitFor(120_000);
    defer _ = waitFor(usual);
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const single = try sandbox.buildSingleFile(.{});
    defer allocator.free(single);
    const games = try sandbox.sub("games");
    defer allocator.free(games);
    var damage: single_file.Damage = undefined;
    const started = single_file.launchIn(allocator, Together.set(single, games), single, games, &damage);
    if (Together.thread) |thread| thread.join();
    var first = (try started).?;
    defer first.deinit();
    try expect(first.extracted);
    try expect(!try Together.unpacked);
}

/// A folder that a start left half written, beside the lock that it may still have.
fn halfWritten(single: []const u8, games: []const u8) ![]u8 {
    var damage: single_file.Damage = undefined;
    var prepared = (try single_file.launchIn(allocator, io, single, games, &damage)).?;
    defer prepared.deinit();
    var dir = try std.Io.Dir.cwd().openDir(io, prepared.dir, .{});
    defer dir.close(io);
    try dir.deleteFile(io, single_file.marker_name);
    try dir.deleteFile(io, launch.file_name);
    try dir.writeFile(io, .{ .sub_path = "game/project.json", .data = "{" });
    return allocator.dupe(u8, prepared.dir);
}

test "a start that hangs while it unpacks keeps no other one from playing, and a whole game waits for nobody" {
    const usual = waitFor(30);
    defer _ = waitFor(usual);
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const single = try sandbox.buildSingleFile(.{});
    defer allocator.free(single);
    const games = try sandbox.sub("games");
    defer allocator.free(games);
    const dir = try halfWritten(single, games);
    defer allocator.free(dir);
    const lock_path = try std.mem.concat(allocator, u8, &.{ dir, single_file.unpacking_suffix });
    defer allocator.free(lock_path);
    const hangs = try std.Io.Dir.cwd().openFile(io, lock_path, .{ .mode = .read_write });
    defer hangs.close(io);
    try expect(try hangs.tryLock(io, .exclusive));

    var damage: single_file.Damage = undefined;
    var start = (try single_file.launchIn(allocator, io, single, games, &damage)).?;
    defer start.deinit();
    try expect(start.extracted);
    const clean = try sandbox.sub("clean");
    defer allocator.free(clean);
    var alone = (try single_file.launchIn(allocator, io, single, clean, &damage)).?;
    defer alone.deinit();
    try expectSameFiles(alone.dir, start.dir);

    // It still hangs, and whoever waited for it now would never be done.
    _ = waitFor(std.math.maxInt(u32));
    var next = (try single_file.launchIn(allocator, io, single, games, &damage)).?;
    defer next.deinit();
    try expect(!next.extracted);
}

/// A disk whose files cannot be locked.
const NoLocks = struct {
    var vtable: std.Io.VTable = undefined;

    fn set() std.Io {
        vtable = io.vtable.*;
        vtable.fileTryLock = tryLock;
        vtable.dirCreateFile = create;
        return .{ .userdata = io.userdata, .vtable = &vtable };
    }

    fn tryLock(_: ?*anyopaque, _: std.Io.File, _: std.Io.File.Lock) std.Io.File.LockError!bool {
        return error.FileLocksUnsupported;
    }

    fn create(ctx: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
        if (options.lock != .none) return error.FileLocksUnsupported;
        return io.vtable.dirCreateFile(ctx, dir, path, options);
    }
};

test "on a disk that keeps no locks a half-written game is unpacked again, without a wait" {
    const usual = waitFor(std.math.maxInt(u32));
    defer _ = waitFor(usual);
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const single = try sandbox.buildSingleFile(.{});
    defer allocator.free(single);
    const games = try sandbox.sub("games");
    defer allocator.free(games);
    const dir = try halfWritten(single, games);
    defer allocator.free(dir);
    const stray = try std.fs.path.join(allocator, &.{ dir, "stray.txt" });
    defer allocator.free(stray);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = stray, .data = "of no game" });

    var damage: single_file.Damage = undefined;
    var start = (try single_file.launchIn(allocator, NoLocks.set(), single, games, &damage)).?;
    defer start.deinit();
    try expect(start.extracted);
    // Whoever may still be writing in there loses nothing.
    try std.Io.Dir.cwd().deleteFile(io, stray);
    const clean = try sandbox.sub("clean");
    defer allocator.free(clean);
    var alone = (try single_file.launchIn(allocator, io, single, clean, &damage)).?;
    defer alone.deinit();
    try expectSameFiles(alone.dir, dir);
}

/// A disk on which another program keeps every file from being deleted.
const Kept = struct {
    var vtable: std.Io.VTable = undefined;

    fn set() std.Io {
        vtable = io.vtable.*;
        vtable.dirDeleteFile = deleteFile;
        return .{ .userdata = io.userdata, .vtable = &vtable };
    }

    fn deleteFile(_: ?*anyopaque, _: std.Io.Dir, _: []const u8) std.Io.Dir.DeleteFileError!void {
        return error.FileBusy;
    }
};

test "a half-written game is unpacked again where nobody may delete what is there of it" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const single = try sandbox.buildSingleFile(.{});
    defer allocator.free(single);
    const games = try sandbox.sub("games");
    defer allocator.free(games);
    const dir = try halfWritten(single, games);
    defer allocator.free(dir);
    var damage: single_file.Damage = undefined;
    var start = (try single_file.launchIn(allocator, Kept.set(), single, games, &damage)).?;
    defer start.deinit();
    try expect(start.extracted);
    const clean = try sandbox.sub("clean");
    defer allocator.free(clean);
    var alone = (try single_file.launchIn(allocator, io, single, clean, &damage)).?;
    defer alone.deinit();
    try expectSameFiles(alone.dir, dir);
}

test "a payload damaged after the build is refused before anything is unpacked" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const single = try sandbox.buildSingleFile(.{});
    defer allocator.free(single);

    // One byte of the game changes on the way to the player's disk.
    var payload = try Payload.open(single);
    const trailer = (try single_file.readTrailer(&payload.reader)).?;
    payload.close();
    try flipByte(single, trailer.offset + trailer.length / 2);

    const games = try sandbox.sub("games");
    defer allocator.free(games);
    var damage: single_file.Damage = undefined;
    try expectError(error.GameFileDamaged, single_file.launchIn(allocator, io, single, games, &damage));
    try expectEqual(single_file.Damage.digest_mismatch, damage);
    try expect(std.mem.indexOf(u8, damage.describe(), "Download it again") != null);
    // Nothing was written: a damaged game never becomes a folder to play.
    try expect(!Sandbox.has(games, &.{}));
}

test "a version 1 file, with no digest, still unpacks, into the same folder" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const single = try sandbox.buildSingleFile(.{});
    defer allocator.free(single);
    const games = try sandbox.sub("games");
    defer allocator.free(games);

    var damage: single_file.Damage = undefined;
    var current = (try single_file.launchIn(allocator, io, single, games, &damage)).?;
    const current_id = current.digest;
    current.deinit();

    // What an engine from before the digest wrote: payload, then a 32-byte
    // trailer with version 1 and nothing between them.
    const old = try sandbox.sub("old.exe");
    defer allocator.free(old);
    {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, single, allocator, .limited(1 << 26));
        defer allocator.free(bytes);
        const trailer = single_file.parseTrailer(bytes[bytes.len - single_file.trailer_len ..][0..single_file.trailer_len], bytes.len).?;
        const payload_end: usize = @intCast(trailer.offset + trailer.length);
        const legacy_trailer = single_file.encodeTrailer(.{ .offset = trailer.offset, .length = trailer.length, .version = single_file.legacy_version });
        const rewritten = try std.mem.concat(allocator, u8, &.{ bytes[0..payload_end], &legacy_trailer });
        defer allocator.free(rewritten);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = old, .data = rewritten });
    }

    var payload = try Payload.open(old);
    defer payload.close();
    const located = try single_file.locate(&payload.reader);
    try expectEqual(single_file.legacy_version, located.payload.version);
    try expect(located.payload.digest == null);

    const old_games = try sandbox.sub("old-games");
    defer allocator.free(old_games);
    var legacy = (try single_file.launchIn(allocator, io, old, old_games, &damage)).?;
    defer legacy.deinit();
    try expect(legacy.extracted);
    // Hashed at start, the same payload has the same id either way.
    try expectEqualStrings(&current_id, &legacy.digest);
    try expect(Sandbox.has(legacy.dir, &.{ "game", "project.json" }));
}

// ─── A signature after the payload ───────────────────────────────────────────

test "an Authenticode signature appended after the payload does not hide the trailer" {
    // D15: append the payload first and sign second. signtool then pads the
    // file to 8 bytes and appends its certificate table, so the trailer is no
    // longer the last 32 bytes. The launcher must still find it — with the
    // padding (a launcher 3 bytes off the alignment) and without.
    for ([_]usize{ 0, 3 }) |misalignment| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        const single = try sandbox.buildSingleFile(.{ .launcher_overlay = misalignment });
        defer allocator.free(single);
        const unsigned = try std.Io.Dir.cwd().statFile(io, single, .{});
        try support.appendAuthenticode(allocator, io, single);
        const signed = try std.Io.Dir.cwd().statFile(io, single, .{});
        try expect(signed.size > unsigned.size + 1000);
        // Aligned, signtool adds no padding; 3 bytes off, it adds 5.
        try expectEqual(misalignment == 0, unsigned.size % 8 == 0);

        var payload = try Payload.open(single);
        defer payload.close();
        const trailer = (try single_file.readTrailer(&payload.reader)) orelse return error.TrailerNotFound;
        try expectEqual(unsigned.size, trailer.offset + trailer.length + single_file.tail_len);

        const games = try sandbox.sub("games");
        defer allocator.free(games);
        var damage: single_file.Damage = undefined;
        var prepared = (try single_file.launchIn(allocator, io, single, games, &damage)).?;
        defer prepared.deinit();
        try expect(prepared.extracted);
        try expect(Sandbox.has(prepared.dir, &.{ "game", "project.json" }));
        var found = (try launch.findIn(allocator, io, prepared.dir)).?;
        defer found.deinit(allocator);
        try expectEqualStrings("My Game", found.config().title);
    }
}

test "a launcher's own signature is dropped when the payload is appended" {
    // A signed launcher (a signed engine, or a single file packed again) has a
    // certificate table that the payload would bury: void, and in the way of
    // the real signature. `pack` copies the image without it and clears the
    // directory entry that pointed at it.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const single = try sandbox.buildSingleFile(.{ .sign_launcher = true });
    defer allocator.free(single);

    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, single, allocator, .limited(1 << 26));
    defer allocator.free(bytes);
    const trailer = single_file.parseTrailer(bytes[bytes.len - single_file.trailer_len ..][0..single_file.trailer_len], bytes.len).?;
    try expectEqual(@as(u64, support.pe_header_size + support.pe_section_size), trailer.offset);
    const entry = bytes[support.security_entry_offset..][0..8];
    const cleared: [8]u8 = @splat(0);
    try expectEqualSlices(&cleared, entry);

    // And packing that single file again (signed, as a player would have it)
    // gives the same bytes: the old payload and the signature both go.
    try support.appendAuthenticode(allocator, io, single);
    const again = try sandbox.buildSingleFileFrom(single, "again");
    defer allocator.free(again);
    const repacked = try std.Io.Dir.cwd().readFileAlloc(io, again, allocator, .limited(1 << 26));
    defer allocator.free(repacked);
    try expectEqualSlices(bytes, repacked);
}

// ─── Refusals a person can act on ────────────────────────────────────────────

test "a truncated download is named as one, not played as the plain engine" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const single = try sandbox.buildSingleFile(.{});
    defer allocator.free(single);
    const full = try std.Io.Dir.cwd().statFile(io, single, .{});
    const image_end = support.pe_header_size + support.pe_section_size;

    // Cut short in the middle, and just after the first tar header began.
    for ([_]u64{ full.size / 2, image_end + 600, image_end + 40 }) |cut| {
        const truncated = try sandbox.sub("truncated.exe");
        defer allocator.free(truncated);
        try copyPrefix(single, truncated, cut);

        var payload = try Payload.open(truncated);
        const located = try single_file.locate(&payload.reader);
        payload.close();
        try expectEqual(single_file.Damage.truncated, located.damaged);

        const games = try sandbox.sub("games");
        defer allocator.free(games);
        var damage: single_file.Damage = undefined;
        try expectError(error.GameFileDamaged, single_file.launchIn(allocator, io, truncated, games, &damage));
        try expectEqual(single_file.Damage.truncated, damage);
        try expect(std.mem.indexOf(u8, damage.describe(), "incomplete") != null);
        try expect(!Sandbox.has(games, &.{}));
    }

    // Cut exactly at the image's end, nothing of the game is left: that is a
    // launcher, and it carries on as the engine.
    const bare = try sandbox.sub("bare.exe");
    defer allocator.free(bare);
    try copyPrefix(single, bare, image_end);
    var payload = try Payload.open(bare);
    defer payload.close();
    try expect((try single_file.locate(&payload.reader)) == .none);
}

test "a trailer whose numbers do not describe the file is damage, not a payload" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const single = try sandbox.buildSingleFile(.{});
    defer allocator.free(single);

    // Someone removed a block from the middle: the trailer's offset + length
    // no longer ends where its tail begins.
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, single, allocator, .limited(1 << 26));
    defer allocator.free(bytes);
    const cut_at = support.pe_header_size + support.pe_section_size + 512;
    const shorter = try std.mem.concat(allocator, u8, &.{ bytes[0..cut_at], bytes[cut_at + 512 ..] });
    defer allocator.free(shorter);
    const edited = try sandbox.sub("edited.exe");
    defer allocator.free(edited);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = edited, .data = shorter });

    var payload = try Payload.open(edited);
    defer payload.close();
    try expectEqual(single_file.Damage.inconsistent, (try single_file.locate(&payload.reader)).damaged);
    try expect(std.mem.indexOf(u8, single_file.Damage.inconsistent.describe(), "Download it again") != null);
}

/// This program's own file, which nobody may open: a virus scanner has it.
const HeldProgram = struct {
    var vtable: std.Io.VTable = undefined;

    fn set() std.Io {
        vtable = io.vtable.*;
        vtable.processExecutableOpen = open;
        return .{ .userdata = io.userdata, .vtable = &vtable };
    }

    fn open(_: ?*anyopaque, _: std.Io.Dir.OpenFileOptions) std.process.OpenExecutableError!std.Io.File {
        return error.AccessDenied;
    }
};

test "a program whose own file cannot be read is not taken for one without a game" {
    var damage: single_file.Damage = undefined;
    try expectError(error.ProgramUnreadable, single_file.prepareSelf(allocator, HeldProgram.set(), &damage));
}

test "the plain engine binary carries no payload and nothing after its image" {
    // The running test executable is a real PE (Windows) or ELF (Linux): the
    // image parser must find its end at the end of the file (a PE's COFF
    // string table and its padding included), or a plain `zigame.exe` could
    // one day be mistaken for a truncated game.
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try std.process.executablePath(io, &path_buffer);
    var payload = try Payload.open(path_buffer[0..length]);
    defer payload.close();
    try expect((try single_file.locate(&payload.reader)) == .none);
    const size = try payload.reader.getSize();
    const image = try single_file.readImage(&payload.reader, size);
    switch (builtin.os.tag) {
        // LLD ends the file at the image. Zig's own COFF linker, used with
        // the self-hosted backend, leaves room after the last section, which
        // the loader ignores and `pack` copies with the launcher.
        .windows => if (builtin.zig_backend == .stage2_llvm)
            try expectEqual(size, std.mem.alignForward(u64, image.end.?, image.alignment))
        else
            try expect(image.end.? <= size),
        // Zig's self-hosted ELF linker leaves slack after the last section
        // (zeroed on a fresh link, or holding moved section bytes after an
        // in-place incremental relink); `locate` above still answers `.none`,
        // and `pack` zeros that slack in any single-file copy.
        .linux => {
            try expect(image.end.? <= size);
        },
        else => {},
    }
}

test "the zeroed room Zig's ELF linker leaves after a Linux launcher does not hide a truncated payload" {
    // Measured on this pin: a Debug x86-64 Linux build ends its last section
    // ~680 KB before the end of the file, and every byte after it is zero.
    // A single file packed over such a launcher starts its payload after
    // that room, so a cut-short download must be recognised there too.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const launcher = try support.minimalElf(allocator, 64 * 1024 + 3);
    defer allocator.free(launcher);
    const executable = try sandbox.sub("zigame");
    defer allocator.free(executable);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = executable, .data = launcher });

    var engine = try Payload.open(executable);
    const read = try single_file.readImage(&engine.reader, launcher.len);
    try expectEqual(@as(u64, support.elf_image_size), read.end.?);
    try expect((try single_file.locate(&engine.reader)) == .none);
    engine.close();

    const single = try sandbox.buildSingleFileFrom(executable, "dist");
    defer allocator.free(single);
    const truncated = try sandbox.sub("truncated");
    defer allocator.free(truncated);
    try copyPrefix(single, truncated, launcher.len + 700);
    var cut = try Payload.open(truncated);
    defer cut.close();
    try expectEqual(single_file.Damage.truncated, (try single_file.locate(&cut.reader)).damaged);
}

test "adversarial: stale bytes left after an ELF's sections do not hide a truncated single-file download" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const launcher = try support.minimalElf(allocator, 64 * 1024 + 3);
    defer allocator.free(launcher);
    // Zig's self-hosted ELF linker leaves moved section bytes in unreferenced
    // slack past the last section on an in-place incremental relink.
    launcher[support.elf_image_size + 64 ..][0..4].* = .{ 0x55, 0x48, 0x89, 0xe5 };
    const executable = try sandbox.sub("zigame");
    defer allocator.free(executable);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = executable, .data = launcher });

    var engine = try Payload.open(executable);
    try expect((try single_file.locate(&engine.reader)) == .none);
    engine.close();

    const single = try sandbox.buildSingleFileFrom(executable, "dist");
    defer allocator.free(single);
    const truncated = try sandbox.sub("truncated-dirty");
    defer allocator.free(truncated);
    try copyPrefix(single, truncated, launcher.len + 700);
    var cut = try Payload.open(truncated);
    defer cut.close();
    try expectEqual(single_file.Damage.truncated, (try single_file.locate(&cut.reader)).damaged);
}

test "a PE's COFF string table is part of its image, so a payload after it is still recognised" {
    // What Zig's linker writes: a symbol table pointer past the last section,
    // no symbols, a string table for the long section names, padded to
    // FileAlignment. A single file packed over it and then truncated must be
    // recognised by the payload that starts after the padding.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const image = try support.minimalPe(allocator);
    defer allocator.free(image);
    const strings = "\x10\x00\x00\x00.debug_info\x00"; // 16 bytes, counting its own length
    std.mem.writeInt(u32, image[support.coff_offset + 8 ..][0..4], @intCast(image.len), .little);
    const padding: [512 - strings.len]u8 = @splat(0);
    const launcher = try std.mem.concat(allocator, u8, &.{ image, strings, &padding });
    defer allocator.free(launcher);
    const executable = try sandbox.sub("zigame.exe");
    defer allocator.free(executable);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = executable, .data = launcher });

    var engine = try Payload.open(executable);
    const read = try single_file.readImage(&engine.reader, launcher.len);
    try expectEqual(@as(u64, image.len + strings.len), read.end.?);
    try expectEqual(@as(u64, 512), read.alignment);
    try expect((try single_file.locate(&engine.reader)) == .none);
    engine.close();

    const single = try sandbox.buildSingleFileFrom(executable, "dist");
    defer allocator.free(single);
    const truncated = try sandbox.sub("truncated.exe");
    defer allocator.free(truncated);
    try copyPrefix(single, truncated, launcher.len + 700);
    var cut = try Payload.open(truncated);
    defer cut.close();
    try expectEqual(single_file.Damage.truncated, (try single_file.locate(&cut.reader)).damaged);
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

fn expectEqualSlices(expected: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualSlices(u8, expected, actual);
}

/// Flip every bit of one byte of `path` in place.
fn flipByte(path: []const u8, offset: u64) !void {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    var byte: [1]u8 = undefined;
    try expectEqual(@as(usize, 1), try file.readPositionalAll(io, &byte, offset));
    byte[0] ^= 0xFF;
    try file.writePositionalAll(io, &byte, offset);
}

/// Write the first `length` bytes of `source` to `destination`.
fn copyPrefix(source: []const u8, destination: []const u8, length: u64) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, source, allocator, .limited(1 << 26));
    defer allocator.free(bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = destination, .data = bytes[0..@intCast(length)] });
}

/// A temp directory with its absolute path, a project in it and a PE-shaped
/// stand-in for the engine executable (the real one is tens of megabytes).
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    const Launcher = struct {
        /// Bytes after the image (an overlay), to put the file off the
        /// 8-byte alignment `signtool` pads to.
        launcher_overlay: usize = 0,
        /// Sign the launcher before the payload is appended.
        sign_launcher: bool = false,
    };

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

    fn has(root: []const u8, parts: []const []const u8) bool {
        var joined: std.ArrayList([]const u8) = .empty;
        defer joined.deinit(allocator);
        joined.append(allocator, root) catch return false;
        joined.appendSlice(allocator, parts) catch return false;
        const full = std.fs.path.join(allocator, joined.items) catch return false;
        defer allocator.free(full);
        std.Io.Dir.cwd().access(io, full, .{}) catch return false;
        return true;
    }

    /// `zigame build --single-file` of a fresh sandbox3d project called "My
    /// Game", over a PE launcher. Returns the single file's path (caller frees).
    fn buildSingleFile(self: *const Sandbox, launcher: Launcher) ![]u8 {
        const executable = try self.sub("zigame.exe");
        defer allocator.free(executable);
        const image = try support.minimalPe(allocator);
        defer allocator.free(image);
        const overlay = [_]u8{ 1, 2, 3, 4, 5, 6, 7 };
        const bytes = try std.mem.concat(allocator, u8, &.{ image, overlay[0..launcher.launcher_overlay] });
        defer allocator.free(bytes);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = executable, .data = bytes });
        if (launcher.sign_launcher) try support.appendAuthenticode(allocator, io, executable);
        return self.buildSingleFileFrom(executable, "dist");
    }

    /// The same build over an explicit launcher, into `<sandbox>/<out>`.
    fn buildSingleFileFrom(self: *const Sandbox, executable: []const u8, out: []const u8) ![]u8 {
        const project_dir = try self.sub("project");
        defer allocator.free(project_dir);
        std.Io.Dir.cwd().access(io, project_dir, .{}) catch {
            var created = try project_mod.Project.createWithOptions(allocator, project_dir, "sandbox3d", "My Game", .{ .git = false });
            created.deinit();
        };
        const out_dir = try self.sub(out);
        defer allocator.free(out_dir);
        var result = try bundle.build(.{
            .allocator = allocator,
            .io = io,
            .project_dir = project_dir,
            .out_dir = out_dir,
            .executable = executable,
            .customize_windows_executable = false,
            .single_file = true,
        }, null);
        defer result.deinit();
        return allocator.dupe(u8, result.single_file.?.path);
    }
};

/// A packed single file opened for reading, with a buffer of its own.
const Payload = struct {
    file: std.Io.File,
    buffer: []u8,
    reader: std.Io.File.Reader,

    fn open(path: []const u8) !Payload {
        const buffer = try allocator.alloc(u8, 64 * 1024);
        errdefer allocator.free(buffer);
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        return .{ .file = file, .buffer = buffer, .reader = file.reader(io, buffer) };
    }

    fn close(self: *Payload) void {
        self.file.close(io);
        allocator.free(self.buffer);
    }
};
