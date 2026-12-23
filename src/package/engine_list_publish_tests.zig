//! Tests for the release side of the list of every release
//! (`engine_list_publish.zig`): made from the pins, signed with a key of the
//! test's own, and read back by the store that fetches by it. Nothing is
//! published and no real key is read.
const std = @import("std");
const list_publish = @import("engine_list_publish.zig");
const list_mod = @import("engine_store_list.zig");
const store_mod = @import("engine_store.zig");
const store_pins = @import("engine_store_pins.zig");
const runtimes = @import("runtimes.zig");
const sign = @import("manifest_sign.zig");
const testing = @import("engine_store_testing.zig");
const update_testing = @import("update_engine_testing.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A folder of pins, a test key, and where the list goes.
const Bench = struct {
    fixture: testing.Fixture = undefined,
    pins: []const u8 = "",
    out: []const u8 = "",
    key_path: []const u8 = "",
    /// What `--replaced` names.
    replaced: []const list_publish.Named = &.{},

    fn init(self: *Bench) !void {
        try self.fixture.init();
        errdefer self.fixture.deinit();
        const arena = self.fixture.arena.allocator();
        const root = self.fixture.sandbox.path();
        self.pins = try std.fs.path.join(arena, &.{ root, "pins" });
        self.out = try std.fs.path.join(arena, &.{ root, "out" });
        self.key_path = try std.fs.path.join(arena, &.{ root, "release.secret" });
        try std.Io.Dir.cwd().createDirPath(io, self.pins);
        try testing.writeFile(self.key_path, try sign.renderSecret(arena, try update_testing.testKey(testing.key_seed)));
    }

    fn deinit(self: *Bench) void {
        self.fixture.deinit();
    }

    fn write(self: *Bench, name: []const u8, bytes: []const u8) !void {
        try testing.writeFile(try std.fs.path.join(self.fixture.arena.allocator(), &.{ self.pins, name }), bytes);
    }

    /// The pin of a fake release, as `release.yml` would have made it.
    fn pin(self: *Bench, version: []const u8) !void {
        const arena = self.fixture.arena.allocator();
        const program = try testing.programOf(version, testing.target);
        defer allocator.free(program);
        try self.write(try std.fmt.allocPrint(arena, "{s}.json", .{version}), try testing.pinFor(arena, version, testing.target, program));
    }

    fn signIt(self: *Bench) !list_publish.Result {
        return list_publish.signPins(self.fixture.arena.allocator(), .{
            .io = io,
            .pins = self.pins,
            .folder = self.out,
            .key_path = self.key_path,
            .public_key = &self.fixture.public,
            .now_seconds = testing.now,
            .replaced = self.replaced,
        });
    }

    /// Signing says `words` and writes nothing.
    fn expectRefused(self: *Bench, words: []const u8) !void {
        switch (try self.signIt()) {
            .signed => return error.TestExpectedRefusal,
            .refused => |why| if (std.mem.indexOf(u8, why, words) == null) {
                std.debug.print("said: {s}\nexpected: {s}\n", .{ why, words });
                return error.TestUnexpectedWords;
            },
        }
        try expect(!testing.exists(self.out));
    }
};

test "the list of releases is made from the pins, and a zigame fetches a release only it names" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    // Written in no order; 1.0.10 is newer than 1.0.9, and a release than its
    // candidates.
    for ([_][]const u8{ "1.1.0", "1.0.10", "1.0.0", "1.1.0-rc.1", "1.0.9" }) |version| try bench.pin(version);
    // A pin whose programs are not known yet, and a file that is no pin.
    try bench.write("1.2.0-rc.1.json", "{\"zigame_runtimes\":1,\"engine\":\"1.2.0-rc.1\",\"targets\":{}}");
    try bench.write("README.md", "# pins\n");

    const signed = (try bench.signIt()).signed;
    const wanted = [_][]const u8{ "1.0.0", "1.0.9", "1.0.10", "1.1.0-rc.1", "1.1.0" };
    try expectEqual(wanted.len, signed.releases.len);
    for (wanted, signed.releases) |version, release| try expectEqualStrings(version, release.version);
    try expectEqual(1, signed.empty.len);
    try expectEqualStrings("1.2.0-rc.1", signed.empty[0]);
    // Good for 180 days, as zigame-update.json is.
    try expectEqual(testing.now + 180 * std.time.s_per_day, signed.expires);

    // The file as a release would serve it: a store that knows 1.0.0 alone
    // learns 1.0.10 from it and fetches it by the digest it names.
    const bytes = testing.readFile(signed.path) orelse return error.TestNoList;
    defer allocator.free(bytes);
    bench.fixture.net.list = bytes;
    try expectEqual(store_mod.Outcome.fetched, (try bench.fixture.fetch("1.0.10")).outcome);
    try expectEqualStrings("1.0.10", (try bench.fixture.store().patchFor(bench.fixture.arena.allocator(), "1.0.0")).?.version);
}

test "the pins zigame carries make a list with the digests they were released with" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    for (store_pins.versions, store_pins.all) |version, bytes| {
        try bench.write(try std.fmt.allocPrint(bench.fixture.arena.allocator(), "{s}.json", .{version}), bytes);
    }
    const signed = (try bench.signIt()).signed;
    try expectEqual(store_pins.versions.len, signed.releases.len + signed.empty.len);
    var known = try runtimes.parse(allocator, store_pins.all[0]);
    defer known.deinit();
    try expectEqualStrings("1.0.0", signed.releases[0].version);
    for (std.enums.values(runtimes.Target)) |target| {
        try expectEqualStrings(known.entry(target).?.sha256, signed.releases[0].targets.get(target).?.sha256);
        try expectEqual(known.entry(target).?.size, signed.releases[0].targets.get(target).?.size);
    }
}

test "a pin that is not a release's stops the signing, and is named" {
    const cases = [_]struct { name: []const u8, bytes: []const u8, words: []const u8 }{
        .{ .name = "1.0.1.json", .bytes = "{\"zigame_runtimes\":1,", .words = "1.0.1.json is no release's runtimes.json" },
        .{ .name = "1.0.1.json", .bytes = "{\"zigame_runtimes\":1,\"engine\":\"1.0.2\",\"targets\":{}}", .words = "1.0.1.json is the pin of zigame 1.0.2, not of 1.0.1" },
        .{ .name = "latest.json", .bytes = "{}", .words = "latest.json: a pin is named after its version" },
        // A program that would come unencrypted, and one with half a digest.
        .{ .name = "1.0.1.json", .bytes = "{\"zigame_runtimes\":1,\"engine\":\"1.0.1\",\"targets\":{\"linux-x86_64\":{\"url\":\"http://example.invalid/z\",\"size\":9,\"sha256\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}}", .words = "https address" },
        .{ .name = "1.0.1.json", .bytes = "{\"zigame_runtimes\":1,\"engine\":\"1.0.1\",\"targets\":{\"linux-x86_64\":{\"url\":\"https://example.invalid/z\",\"size\":9,\"sha256\":\"aaaa\"}}}", .words = "SHA-256" },
    };
    for (cases) |case| {
        var bench: Bench = .{};
        try bench.init();
        defer bench.deinit();
        try bench.pin("1.0.0");
        try bench.write(case.name, case.bytes);
        try bench.expectRefused(case.words);
    }
    // No pin at all, or only ones with no program.
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    try bench.expectRefused("names a program");
}

test "a release the list published before names is never left out and never changed" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    const arena = bench.fixture.arena.allocator();
    // Published long ago and past its date: what it promised still holds.
    const before = try testing.listOf(arena, &.{ "1.0.0", "1.0.1" }, testing.key_seed, testing.now - 1000);
    defer allocator.free(before);
    try bench.write(list_mod.file_name, before);
    try bench.pin("1.0.0");
    try bench.pin("1.1.0");
    try bench.expectRefused("zigame 1.0.1 for linux-x86_64 is in the list published before and has no pin here");

    try bench.write("1.0.1.json", try testing.pinFor(arena, "1.0.1", testing.target, "\x7fELF built again"));
    try bench.expectRefused("zigame 1.0.1 for linux-x86_64 is not the program the list published before names");

    try bench.pin("1.0.1");
    const signed = (try bench.signIt()).signed;
    try expectEqual(3, signed.releases.len);

    // One that is not the release key's was never published by us.
    const other = try testing.listOf(arena, &.{"1.0.0"}, testing.key_seed + 1, testing.now);
    defer allocator.free(other);
    try bench.write(list_mod.file_name, other);
    try std.Io.Dir.cwd().deleteTree(io, bench.out);
    try bench.expectRefused("is not a list signed with the release key");
}

test "a release's file that was replaced is taken once it is named, and nothing else is" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    const arena = bench.fixture.arena.allocator();
    const before = try testing.listOf(arena, &.{ "1.0.0", "1.0.1" }, testing.key_seed, testing.now - 1000);
    defer allocator.free(before);
    try bench.write(list_mod.file_name, before);
    // Both releases' files were replaced after that list was published.
    const again = "\x7fELF signed after the list was made";
    for ([_][]const u8{ "1.0.0.json", "1.0.1.json" }, [_][]const u8{ "1.0.0", "1.0.1" }) |name, version|
        try bench.write(name, try testing.pinFor(arena, version, testing.target, again));
    try bench.expectRefused("--replaced 1.0.0/linux-x86_64");
    // Another release's file is not this one, and neither is another platform's.
    bench.replaced = &.{.{ .version = "1.0.1", .target = testing.target }};
    try bench.expectRefused("--replaced 1.0.0/linux-x86_64");
    const entry = try testing.entryFor(arena, "1.0.0", again);
    const one = try std.fmt.allocPrint(arena, "{{\"url\":\"{s}\",\"size\":{d},\"sha256\":\"{s}\"}}", .{ entry.url, entry.size, entry.sha256 });
    try bench.write("1.0.0.json", try std.fmt.allocPrint(arena, "{{\"zigame_runtimes\":1,\"engine\":\"1.0.0\",\"targets\":{{\"linux-x86_64\":{s},\"windows-x86_64\":{s}}}}}", .{ one, one }));
    bench.replaced = &.{.{ .version = "1.0.0", .target = .windows_x86_64 }};
    try bench.expectRefused("--replaced 1.0.0/linux-x86_64");
    // The list published before promised two, and the second is not named.
    bench.replaced = &.{.{ .version = "1.0.0", .target = testing.target }};
    try bench.expectRefused("zigame 1.0.1 for linux-x86_64 is not the program the list published before names");

    bench.replaced = &.{ .{ .version = "1.0.0", .target = testing.target }, .{ .version = "1.0.1", .target = testing.target } };
    const signed = (try bench.signIt()).signed;
    try expectEqual(2, signed.replaced.len);
    const first = try testing.programOf("1.0.0", testing.target);
    defer allocator.free(first);
    try expectEqualStrings("1.0.0", signed.replaced[0].version);
    try expectEqual(testing.target, signed.replaced[0].target);
    try expectEqualStrings((try testing.entryFor(arena, "1.0.0", first)).sha256, signed.replaced[0].was.sha256);
    try expectEqualStrings((try testing.entryFor(arena, "1.0.0", again)).sha256, signed.replaced[0].is.sha256);
    try expectEqual(first.len, signed.replaced[0].was.size);
    try expectEqual(again.len, signed.replaced[0].is.size);

    // Named, and the same file as before: nothing was replaced, and nothing is said of it.
    try bench.pin("1.0.0");
    try expectEqual(1, (try bench.signIt()).signed.replaced.len);
    // A release that is gone is not one whose file was replaced, named or not.
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(arena, &.{ bench.pins, "1.0.1.json" }));
    try std.Io.Dir.cwd().deleteTree(io, bench.out);
    try bench.expectRefused("--replaced names zigame 1.0.1 for linux-x86_64, and no pin here has it");
    bench.replaced = &.{};
    try bench.expectRefused("zigame 1.0.1 for linux-x86_64 is in the list published before and has no pin here");
    // Neither is a version nobody released: a slip in the name is told.
    try bench.pin("1.0.1");
    bench.replaced = &.{.{ .version = "1.0.7", .target = testing.target }};
    try bench.expectRefused("--replaced names zigame 1.0.7 for linux-x86_64, and no pin here has it");
}

test "what --replaced names is read whole or not at all" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const two = (try list_publish.namedIn(arena, "1.0.1/macos-aarch64,1.1.0-rc.1/windows-x86_64")).?;
    try expectEqual(2, two.len);
    try expectEqualStrings("1.0.1", two[0].version);
    try expectEqual(runtimes.Target.macos_aarch64, two[0].target);
    try expectEqualStrings("1.1.0-rc.1", two[1].version);
    for ([_][]const u8{ "", "1.0.1", "1.0.1/", "1.0.1/amiga", "/macos-aarch64", "v1.0.1/macos-aarch64", "1.0.1/macos-aarch64,", "1.0.1/macos-aarch64/x" }) |text|
        try expectEqual(null, try list_publish.namedIn(arena, text));
}

test "a list signed while the clock was ahead keeps no later one out" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    const arena = bench.fixture.arena.allocator();
    const usual = testing.now + 180 * std.time.s_per_day;
    // Signed a year too late by its own clock, and a person has it.
    const ahead = usual + 365 * std.time.s_per_day;
    const before = try testing.listOf(arena, &.{"1.0.0"}, testing.key_seed, ahead);
    defer allocator.free(before);
    bench.fixture.net.list = before;
    const store = bench.fixture.store();
    try expectEqual(store_mod.Outcome.refreshed, try store.refreshList(arena, .{ .fetcher = bench.fixture.net.fetcher(), .version = "", .now_seconds = testing.now }));

    try bench.write(list_mod.file_name, before);
    try bench.pin("1.0.0");
    try bench.pin("1.0.1");
    const signed = (try bench.signIt()).signed;
    try expectEqual(ahead + 1, signed.expires);
    try expect(signed.past_usual);
    const bytes = testing.readFile(signed.path) orelse return error.TestNoList;
    defer allocator.free(bytes);
    bench.fixture.net.list = bytes;
    try expectEqual(store_mod.Outcome.fetched, (try bench.fixture.fetch("1.0.1")).outcome);

    // One signed on a good clock is good for the usual time and no more, the
    // same second as the one before included.
    for ([_]i64{ usual - 60, usual }, [_]i64{ usual, usual + 1 }, [_]bool{ false, true }) |was, is, past_usual| {
        const good = try testing.listOf(arena, &.{"1.0.0"}, testing.key_seed, was);
        defer allocator.free(good);
        try bench.write(list_mod.file_name, good);
        const again = (try bench.signIt()).signed;
        try expectEqual(is, again.expires);
        try expectEqual(past_usual, again.past_usual);
    }
    // The last date there is stays the last.
    const never = try testing.listOf(arena, &.{"1.0.0"}, testing.key_seed, std.math.maxInt(i64));
    defer allocator.free(never);
    try bench.write(list_mod.file_name, never);
    try expectEqual(std.math.maxInt(i64), (try bench.signIt()).signed.expires);
}

test "a key no zigame checks with signs nothing, and neither does a file that is no key" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    const arena = bench.fixture.arena.allocator();
    try bench.pin("1.0.0");
    try testing.writeFile(bench.key_path, try sign.renderSecret(arena, try update_testing.testKey(testing.key_seed + 1)));
    try bench.expectRefused("is not the release key built into zigame");
    try testing.writeFile(bench.key_path, "not a key");
    try bench.expectRefused("is no secret key of zigame's");
    bench.key_path = try std.fs.path.join(arena, &.{ bench.fixture.sandbox.path(), "nothing.secret" });
    try bench.expectRefused("the key could not be read from");
    // The key every zigame checks with is the default.
    const defaults: list_publish.Options = .{ .io = io, .pins = "", .folder = "", .key_path = "" };
    try expectEqualStrings(@import("update_release_key.zig").public_key, defaults.public_key);
}
