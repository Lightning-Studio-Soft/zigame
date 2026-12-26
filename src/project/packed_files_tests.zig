//! `packed_files.zig`: every kind of build zigame writes is known by what is in it,
//! whatever it is called, and everything else is the game's own.
const std = @import("std");
const carried_files = @import("carried_files.zig");
const deb = @import("../package/deb.zig");
const linux = @import("../package/linux.zig");
const mac_app = @import("../package/mac_app.zig");
const notices = @import("../package/notices.zig");
const ops_mod = @import("../ops/ops.zig");
const packed_files = @import("packed_files.zig");
const private_files = @import("private_files.zig");
const publish_zip = @import("../package/publish_zip.zig");
const single_file = @import("../package/single_file.zig");
const targz = @import("../package/targz.zig");
const web_archive = @import("../package/web_archive.zig");

const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const testing = std.testing;
const Inside = std.meta.Tag(packed_files.Inside);

/// The head of a Linux program for x86-64, which a `.deb` is only made for.
const elf = "\x7fELF\x02\x01\x01\x00" ++ "\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x02\x00\x3e\x00\x01\x00\x00\x00" ++ " stands in for zigame";

/// A folder for what is packed (`base/made/Older/` is a game's), and a project
/// beside it that gets it all.
const Bench = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    base: []const u8 = "",

    fn init(self: *Bench) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}), .arena_state = .init(allocator) };
        errdefer self.deinit();
        self.base = try self.tmp.dir.realPathFileAlloc(io, ".", self.arena());
        try self.write("made/Older/Older", elf);
        try self.write("made/Older/THIRD_PARTY_NOTICES.md", notices.third_party);
        try self.write("made/Older/zigame-launch.json", "{\"zigame_launch\":1,\"name\":\"Older\",\"version\":\"1.0.0\"}");
        try self.write("made/Older/game/project.json", "{\"name\":\"Older\"}");
        try self.write("made/Older/game/server/.env", "API_KEY=for this person alone\n");
        try self.write("made/Older/game/scenes/main.json", "{}");
        try self.tmp.dir.createDirPath(io, "game/data");
        try self.tmp.dir.createDirPath(io, "out");
    }

    fn deinit(self: *Bench) void {
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    fn arena(self: *Bench) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn at(self: *Bench, path: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena(), &.{ self.base, path });
    }

    fn write(self: *Bench, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |folder| try self.tmp.dir.createDirPath(io, folder);
        try self.tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    fn read(self: *Bench, path: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, path, self.arena(), .limited(16 << 20));
    }

    /// Every kind of build, each as `game/data/<kind>.old`: no name says what it is.
    fn packAll(self: *Bench) ![]const []const u8 {
        const made = try self.at("made/Older");
        const out = try self.at("out");
        const names: linux.Options = .{ .name = "Older", .version = "1.0.0" };
        var tarball = try linux.write(allocator, io, made, out, names);
        defer tarball.deinit();
        try self.move(tarball.archive_path, "linux");
        _ = try targz.write(allocator, io, made, try self.at("game/data/tar.old"), .{ .prefix = "Older", .compression = .none });
        _ = try targz.write(allocator, io, made, try self.at("game/data/update.old"), .{ .prefix = "Older", .executable_name = "Older", .others_in = "beside", .kept_at_root = &.{ "Older", "zigame-launch.json" } });
        _ = try publish_zip.write(allocator, io, made, try self.at("game/data/share.old"), .{ .prefix = "Older" });
        var package = try deb.write(allocator, io, made, out, .{ .name = "Older" });
        defer package.deinit();
        try self.move(package.path, "deb");
        var app = try mac_app.write(allocator, io, made, try self.at("mac"), .{ .name = "Older" });
        defer app.deinit();
        _ = try publish_zip.write(allocator, io, try self.at("mac"), try self.at("game/data/mac.old"), .{});
        const program = try self.at("game/data/program.old");
        _ = try single_file.pack(.{ .allocator = allocator, .io = io, .host = try self.at("made/Older/Older"), .bundle_root = made, .launch_file = "zigame-launch.json", .game_dir = "game", .out_path = program });
        try self.write("page/index.html", "<html>");
        try self.write("page/zigame.js", "//");
        try self.write("page/zigame.wasm", "\x00asm");
        _ = try web_archive.write(.{ .allocator = allocator, .io = io, .project_dir = try self.at("made/Older/game"), .launch_json = "{}", .out_path = try self.at("page/game.tar"), .rule = .{} });
        try self.write("game/data/page_game.old", try self.read("page/game.tar"));
        _ = try publish_zip.write(allocator, io, try self.at("page"), try self.at("game/data/page.old"), .{});
        return &.{ "linux", "tar", "update", "share", "deb", "mac", "program", "page_game", "page" };
    }

    fn move(self: *Bench, path: []const u8, kind: []const u8) !void {
        try Dir.cwd().rename(path, Dir.cwd(), try std.fmt.allocPrint(self.arena(), "{s}/game/data/{s}.old", .{ self.base, kind }), io);
    }

    fn look(self: *Bench, path: []const u8) !Inside {
        var folder = try self.tmp.dir.openDir(io, std.fs.path.dirname(path).?, .{});
        defer folder.close(io);
        var buffer: [packed_files.max_path]u8 = undefined;
        return packed_files.look(io, folder, std.fs.path.basename(path), &buffer, null);
    }
};

fn lookIn(bytes: []const u8, limits: packed_files.Limits) Inside {
    var buffer: [packed_files.max_path]u8 = undefined;
    return packed_files.lookIn(.{ .bytes = bytes }, limits, &buffer);
}

test "packed files: each kind of build that zigame writes stays out of the next, whatever it is called" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    for (try bench.packAll()) |kind| {
        errdefer std.debug.print("the kind: {s}\n", .{kind});
        try testing.expectEqual(.build, try bench.look(try std.fmt.allocPrint(bench.arena(), "game/data/{s}.old", .{kind})));
    }
    try bench.write("game/project.json", "{}");
    const files = try carried_files.list(bench.arena(), io, try bench.at("game"), .{});
    errdefer for (files) |file| std.debug.print("carried: {s}\n", .{file.path});
    try testing.expectEqual(@as(usize, 1), files.len);
}

test "packed files: a game's own archive goes along, and a build says what it holds that may be a key" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    try bench.write("made/levels/one.json", "{}");
    try bench.write("made/levels/THIRD_PARTY_NOTICES.md", "# Third-party notices\n\nof somebody else's work, and long enough to be read\n");
    try bench.write("made/levels/zigame.js", "a level called so");
    const plain = [_][]const u8{ "levels.zip", "levels.tar", "levels.tar.gz" };
    const with_key = [_][]const u8{ "more.zip", "more.tar", "more.tar.gz" };
    for ([_][3][]const u8{ plain, with_key }) |names| {
        const from = try bench.at("made/levels");
        const root = try bench.at("game/data");
        _ = try publish_zip.write(allocator, io, from, try std.fs.path.join(bench.arena(), &.{ root, names[0] }), .{ .prefix = "levels" });
        _ = try targz.write(allocator, io, from, try std.fs.path.join(bench.arena(), &.{ root, names[1] }), .{ .prefix = "levels", .compression = .none });
        _ = try targz.write(allocator, io, from, try std.fs.path.join(bench.arena(), &.{ root, names[2] }), .{ .prefix = "levels" });
        try bench.write("made/levels/server/prod.env", "API_KEY=for this person alone\n");
    }
    for (plain) |name| try testing.expectEqual(.nothing, try bench.look(try std.fs.path.join(bench.arena(), &.{ "game/data", name })));
    // Three that are called like a build, and are none.
    try bench.write("game/data/notes.zip", "not packed at all");
    try bench.write("game/data/empty.tar.gz", "");
    try bench.write("game/tools/make.exe", "MZ somebody's program, with more behind it than a head needs to have");
    try testing.expectEqual(@as(usize, 9), (try carried_files.list(bench.arena(), io, try bench.at("game"), .{})).len);

    const found = try private_files.notable(bench.arena(), io, try bench.at("game"), .{});
    try testing.expect(found.left_out == null);
    try testing.expectEqual(with_key.len, found.along.len);
    const paths = [_][]const u8{ "data/more.tar", "data/more.tar.gz", "data/more.zip" };
    for (found.along, paths) |file, path| {
        try testing.expectEqualStrings(path, file.path);
        try testing.expectEqualStrings("levels/server/prod.env", file.what.holds);
    }
}

test "packed files: an installer is known by the recipe beside it, and a build says so of one that it cannot look into" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    for ([_][2][]const u8{ .{ "Older-1.0.0.dmg", "make_dmg.sh" }, .{ "older-1.0.0-x86_64.AppImage", "make_appimage.sh" }, .{ "Older-setup.exe", "Older.iss" } }) |pair| {
        errdefer std.debug.print("the installer: {s}\n", .{pair[0]});
        const builds = try std.fs.path.join(bench.arena(), &.{ "game/builds", pair[0] });
        try bench.write(builds, elf);
        try testing.expectEqual(.sealed, try bench.look(builds));
        try bench.write(try std.fs.path.join(bench.arena(), &.{ "game/builds", pair[1] }), "how it is made");
        try testing.expectEqual(.build, try bench.look(builds));
    }
    try bench.write("game/tools/helper.dmg", "somebody's");
    const found = try private_files.notable(bench.arena(), io, try bench.at("game"), .{});
    try testing.expectEqual(@as(usize, 1), found.along.len);
    try testing.expectEqualStrings("tools/helper.dmg", found.along[0].path);
    try testing.expect(found.along[0].what == .sealed);
    try testing.expectEqual(@as(usize, 3), found.left_out.?.paths.len);
}

test "packed files: a damaged archive stops nothing, and neither does one without an end" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    var random: std.Random.DefaultPrng = .init(0x5a19);
    for (try bench.packAll()) |kind| {
        const whole = try bench.read(try std.fmt.allocPrint(bench.arena(), "game/data/{s}.old", .{kind}));
        const bytes = try bench.arena().dupe(u8, whole);
        // Cut off anywhere, and with some bytes changed: any answer is one.
        for (0..60) |_| {
            _ = lookIn(bytes[0..random.random().uintLessThan(usize, bytes.len)], .{});
            for (0..3) |_| bytes[random.random().uintLessThan(usize, bytes.len)] = random.random().int(u8);
            _ = lookIn(bytes, .{});
            @memcpy(bytes, whole);
        }
        try bench.write("game/data/damaged.zip", bytes[0 .. bytes.len / 3]);
        _ = try carried_files.list(bench.arena(), io, try bench.at("game"), .{});
    }

    // One that goes on and on is looked at so far: what it is known by comes after that.
    const level: [2048]u8 = @splat('x');
    for (0..40) |index| try bench.write(try std.fmt.allocPrint(bench.arena(), "long/game/{d:0>2}.dat", .{index}), &level);
    try bench.write("long/zigame-launch.json", "{}");
    _ = try targz.write(allocator, io, try bench.at("long"), try bench.at("game/data/long.tar.gz"), .{ .prefix = "Long" });
    _ = try targz.write(allocator, io, try bench.at("long"), try bench.at("game/data/long.tar"), .{ .prefix = "Long", .compression = .none });
    const long = try bench.read("game/data/long.tar.gz");
    try testing.expectEqual(.build, lookIn(long, .{}));
    try testing.expectEqual(.sealed, lookIn(long, .{ .unpacked = 40 * 2048 }));
    try testing.expectEqual(.sealed, lookIn(long, .{ .entries = 40 }));
    try testing.expectEqual(.sealed, lookIn(try bench.read("game/data/long.tar"), .{ .entries = 40 }));
}

test "packed files: a build whose files are more than is looked at is known by its notices" {
    try testing.expect(std.mem.startsWith(u8, notices.third_party, packed_files.notices_head));
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    try bench.tmp.dir.deleteFile(io, "made/Older/zigame-launch.json");
    _ = try targz.write(allocator, io, try bench.at("made/Older"), try bench.at("game/data/old.bin2"), .{ .prefix = "Older" });
    try testing.expectEqual(.build, try bench.look("game/data/old.bin2"));
    // The launcher comes first, and is passed over as a program.
    const bytes = try bench.read("game/data/old.bin2");
    const notices_len = std.mem.alignForward(u64, notices.third_party.len, 512) + 512;
    try testing.expectEqual(.build, lookIn(bytes, .{ .unpacked = notices_len }));
    try testing.expectEqual(.sealed, lookIn(bytes, .{ .unpacked = notices_len, .programs = 512 }));
}

/// Long enough ago for what is found to be remembered.
fn age(bench: *Bench, path: []const u8, seconds: i96) !void {
    const file = try bench.tmp.dir.openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    const when: std.Io.Timestamp = .fromNanoseconds(seconds * std.time.ns_per_s);
    try file.setTimestamps(io, .{ .access_timestamp = .{ .new = when }, .modify_timestamp = .{ .new = when } });
}

test "packed files: what an archive is is remembered until it changes, so that a second look reads no more than its head" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const path = "game/data/older.old";
    _ = try targz.write(allocator, io, try bench.at("made/Older"), try bench.at(path), .{ .prefix = "Older", .compression = .none });
    const build = try bench.read(path);
    // As long, of the same kind, and none.
    const other = try bench.arena().dupe(u8, build);
    @memset(other[512..], 0);

    // One that is written this moment may be written again before the disk's clock goes on.
    for ([_][]const u8{ build, other, build }, [_]Inside{ .build, .nothing, .build }) |bytes, found| {
        try bench.write(path, bytes);
        try testing.expectEqual(found, try bench.look(path));
    }
    try age(&bench, path, 1_500_000_000);
    try testing.expectEqual(.build, try bench.look(path));
    // Only its time says that it is another one.
    try bench.write(path, other);
    try age(&bench, path, 1_500_000_000);
    try testing.expectEqual(.build, try bench.look(path));
    try age(&bench, path, 1_500_000_100);
    try testing.expectEqual(.nothing, try bench.look(path));

    // The name that is in one is remembered with it.
    try bench.write("made/levels/server/prod.env", "API_KEY=for this person alone\n");
    _ = try targz.write(allocator, io, try bench.at("made/levels"), try bench.at("game/data/levels.old"), .{ .prefix = "levels", .compression = .none });
    try age(&bench, "game/data/levels.old", 1_500_000_000);
    for (0..2) |_| {
        const found = try private_files.notable(bench.arena(), io, try bench.at("game"), .{});
        try testing.expectEqual(@as(usize, 1), found.along.len);
        try testing.expectEqualStrings("levels/server/prod.env", found.along[0].what.holds);
    }
}

test "packed files: a look has only so long, one that took longer is not begun again with as little time, and a build takes the time" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const path = "game/data/older.old";
    _ = try targz.write(allocator, io, try bench.at("made/Older"), try bench.at(path), .{ .prefix = "Older" });
    try age(&bench, path, 1_500_000_000);
    var folder = try bench.tmp.dir.openDir(io, "game/data", .{});
    defer folder.close(io);
    var buffer: [packed_files.max_path]u8 = undefined;
    const moment: std.Io.Duration = .fromNanoseconds(1);

    var none: packed_files.Patience = .{ .left = .zero };
    try testing.expectEqual(.unlooked, std.meta.activeTag(packed_files.look(io, folder, "older.old", &buffer, &none)));
    // What is no archive takes no time.
    try bench.write("game/data/table.bin", "\x01\x02\x03 a table of the game's");
    try testing.expectEqual(.nothing, std.meta.activeTag(packed_files.look(io, folder, "table.bin", &buffer, &none)));

    var short: packed_files.Patience = .{ .left = moment };
    try testing.expectEqual(.unlooked, std.meta.activeTag(packed_files.look(io, folder, "older.old", &buffer, &short)));
    try testing.expectEqual(@as(i96, 0), short.left.nanoseconds);
    short = .{ .left = moment };
    try testing.expectEqual(.unlooked, std.meta.activeTag(packed_files.look(io, folder, "older.old", &buffer, &short)));
    try testing.expectEqual(moment.nanoseconds, short.left.nanoseconds);

    // With more, and as a build does: it is known from then on.
    var long: packed_files.Patience = .{ .left = .fromSeconds(3600) };
    try testing.expectEqual(.build, std.meta.activeTag(packed_files.look(io, folder, "older.old", &buffer, &long)));
    try testing.expect(long.left.nanoseconds < 3600 * std.time.ns_per_s);
    try testing.expectEqual(.build, std.meta.activeTag(packed_files.look(io, folder, "older.old", &buffer, &none)));
}

test "packed files: a check in the editor says which archive it had no time for, and names it once a check in a terminal had" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const root = try bench.at("play");
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Play", .{ .git = false });
    project.deinit();
    const path = "play/data/older.tgz";
    try bench.tmp.dir.createDirPath(io, "play/data");
    _ = try targz.write(allocator, io, try bench.at("made/Older"), try bench.at(path), .{ .prefix = "Older" });
    try age(&bench, path, 1_500_000_000);

    const usual = packed_files.Patience.of_editor;
    packed_files.Patience.of_editor = .{ .left = .zero };
    defer packed_files.Patience.of_editor = usual;
    const session = try ops_mod.Session.open(allocator, io, root);
    defer session.deinit();
    const no_time = "this check had no time left to look into it";
    const is_build = "it stays out of every build: an older build is no part of the game";
    // A host that draws frames is one from its first pump on.
    for ([_]bool{ true, false, true }, [_][]const u8{ no_time, is_build, is_build }) |frames, says| {
        errdefer std.debug.print("in the editor: {}, wanted: {s}\n", .{ frames, says });
        session.history_start.host_steps = frames;
        const result = try session.ops().check(bench.arena());
        const said = for (result.diagnostics) |diagnostic| {
            if (diagnostic.path) |of| if (std.mem.eql(u8, of, "data/older.tgz")) break diagnostic;
        } else return error.NothingSaid;
        try testing.expect(std.mem.startsWith(u8, said.message, says));
        try testing.expectEqual(.info, said.severity);
    }
}

/// `bytes`, a `.zip`, with the second record that one of 65,535 files or 4 GB has.
fn largeZip(arena: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const at = std.mem.lastIndexOf(u8, bytes, "PK\x05\x06").?;
    var second: [56 + 20]u8 = @splat(0);
    @memcpy(second[0..4], "PK\x06\x06");
    std.mem.writeInt(u64, second[4..12], second.len - 20 - 12, .little);
    for ([_]usize{ 24, 32 }) |place| std.mem.writeInt(u64, second[place..][0..8], std.mem.readInt(u16, bytes[at + 10 ..][0..2], .little), .little);
    std.mem.writeInt(u64, second[40..48], std.mem.readInt(u32, bytes[at + 12 ..][0..4], .little), .little);
    @memcpy(second[56..60], "PK\x06\x07");
    std.mem.writeInt(u64, second[64..72], at, .little);
    const large = try std.mem.concat(arena, u8, &.{ bytes[0..at], &second, bytes[at..] });
    @memset(large[at + second.len ..][8..20], 0xff);
    return large;
}

/// The `.gz` of `bytes` as far as one block of it goes, not packed any smaller.
fn storedGz(arena: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const len: u16 = @intCast(@min(bytes.len, 60_000));
    var block: [5]u8 = .{ 1, 0, 0, 0, 0 };
    std.mem.writeInt(u16, block[1..3], len, .little);
    std.mem.writeInt(u16, block[3..5], ~len, .little);
    return std.mem.concat(arena, u8, &.{ "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03", &block, bytes[0..len] });
}

test "packed files: a .zip behind a program and one with a great many files are read, and what can't be read to its end is said to go along" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const arena = bench.arena();
    _ = try bench.packAll();
    const zip = try bench.read("game/data/share.old");
    const other_deb = try arena.dupe(u8, try bench.read("game/data/deb.old"));
    // Another program packs it so.
    @memcpy(other_deb[std.mem.indexOf(u8, other_deb, "control.tar.gz").?..][0.."control.tar.xz".len], "control.tar.xz");
    try bench.write("nested/levels/older.zip", zip);
    _ = try publish_zip.write(allocator, io, try bench.at("nested"), try bench.at("game/data/nested.zip"), .{});
    const table: [600]u8 = @splat('7');
    const tar = try bench.read("game/data/tar.old");

    const large = try largeZip(arena, zip);
    for ([_]struct { name: []const u8, bytes: []const u8, found: Inside }{
        .{ .name = "older.exe", .bytes = try std.mem.concat(arena, u8, &.{ elf, zip }), .found = .build },
        .{ .name = "large.zip", .bytes = large, .found = .build },
        .{ .name = "cut.zip", .bytes = zip[0 .. zip.len / 2], .found = .sealed },
        .{ .name = "cut.tgz", .bytes = (try storedGz(arena, tar))[0..1024], .found = .sealed },
        .{ .name = "cut.tar", .bytes = tar[0..1024], .found = .sealed },
        .{ .name = "other.deb", .bytes = other_deb, .found = .sealed },
        .{ .name = "nested.zip", .bytes = try bench.read("game/data/nested.zip"), .found = .sealed },
        .{ .name = "older.tar.xz", .bytes = "\xfd7zXZ\x00", .found = .sealed },
        .{ .name = "older.TAR.BZ2", .bytes = "BZh91AY&SY", .found = .sealed },
        .{ .name = "older.7z", .bytes = "7z\xbc\xaf\x27\x1c", .found = .sealed },
        // One of that name that is a `.zip` all the same.
        .{ .name = "older.rar", .bytes = zip, .found = .build },
        // Of these nothing is said.
        .{ .name = "table.csv.gz", .bytes = try storedGz(arena, &table), .found = .nothing },
        .{ .name = "libzip.a", .bytes = "!<arch>\nzip.o/          0           0     0     644     4         `\n1234", .found = .nothing },
        .{ .name = "map.xz", .bytes = "\xfd7zXZ\x00", .found = .nothing },
    }) |one| {
        errdefer std.debug.print("{s}\n", .{one.name});
        const path = try std.fs.path.join(arena, &.{ "game/other", one.name });
        try bench.write(path, one.bytes);
        try testing.expectEqual(one.found, try bench.look(path));
    }
}
