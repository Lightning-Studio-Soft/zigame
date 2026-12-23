//! Tests for the engines kept side by side (`engine_store.zig`): what is
//! believed, what is fetched and when, and what a damaged file does. Every
//! store is in a temp folder, every key and release is made up.
const std = @import("std");
const builtin = @import("builtin");
const runtimes = @import("runtimes.zig");
const store_mod = @import("engine_store.zig");
const list_mod = @import("engine_store_list.zig");
const pins_mod = @import("engine_store_pins.zig");
const testing = @import("engine_store_testing.zig");
const update_testing = @import("update_engine_testing.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Fixture = testing.Fixture;

test "engine store: every pin in runtimes/ is one this zigame carries, and reads" {
    var dir = try std.Io.Dir.cwd().openDir(io, "src/package/runtimes", .{ .iterate = true });
    defer dir.close(io);
    var files: usize = 0;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |item| {
        const version = std.mem.cutSuffix(u8, item.name, ".json") orelse continue;
        files += 1;
        for (pins_mod.versions) |listed| {
            if (std.mem.eql(u8, listed, version)) break;
        } else {
            std.debug.print("runtimes/{s} is not in engine_store_pins.zig: a project on {s} could not get its engine back\n", .{ item.name, version });
            return error.PinNotCarried;
        }
    }
    try expectEqual(pins_mod.versions.len, files);
    for (pins_mod.versions, pins_mod.all) |version, text| {
        var manifest = try runtimes.parse(allocator, text);
        defer manifest.deinit();
        try expectEqualStrings(version, manifest.engine());
    }
}

test "engine store: 1.0.0 is known with no list at all, by the digest this zigame carries" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (std.enums.values(runtimes.Target)) |target| {
        const store: store_mod.Store = .{ .allocator = allocator, .io = io, .dir = null, .target = target };
        const release = (try store.release(arena, "1.0.0")).?;
        // As its own program on Windows alone.
        try expectEqualStrings(if (target == .windows_x86_64) "1.0.0" else "1.0.1", release.version);
        try expectEqual(store_mod.Release.From.pinned, release.from);
        try expect(release.entry.?.size > 1024 * 1024);
        try expect(try store.locate(arena, null, "1.0.0") == .missing);
    }
    const nowhere: store_mod.Store = .{ .allocator = allocator, .io = io, .dir = null, .target = null };
    try expect(try nowhere.locate(arena, null, "1.0.0") == .no_build);
}

test "engine store: where 1.0.0 does not start on every computer, 1.0.1 runs its projects, and nowhere else" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const program = try testing.programOf("1.0.1", testing.target);
    defer allocator.free(program);
    var store = fixture.store();
    store.stand_ins = &pins_mod.stand_ins;
    // Not until 1.0.1's program is known.
    try expectEqualStrings("1.0.0", (try store.release(arena, "1.0.0")).?.version);
    store.pins = &.{ fixture.pins[0], try testing.pinFor(arena, "1.0.1", testing.target, program) };
    try expectEqualStrings("1.0.1", (try store.release(arena, "1.0.0")).?.version);
    try expectEqualStrings("1.0.1", (try store.locate(arena, null, "1.0.0")).missing.version);

    const done = try store.fetch(arena, .{ .fetcher = fixture.net.fetcher(), .version = "1.0.0", .now_seconds = testing.now });
    try expectEqual(store_mod.Outcome.fetched, done.outcome);
    try expectEqual(1, fixture.net.asked.items.len);
    try expectEqualStrings("https://example.invalid/v1.0.1/zigame", fixture.net.asked.items[0]);
    // The project names 1.0.0 as before, and 1.0.1 is what starts.
    const engine = (try store.locate(arena, null, "1.0.0")).ready;
    try expectEqualStrings("1.0.1", engine.version);
    try expectEqualStrings(done.path, engine.path);

    // Another version, and another platform, take no fix by themselves.
    try expect(try store.release(arena, "1.0.2") == null);
    store.target = .windows_x86_64;
    try expectEqualStrings("1.0.0", (try store.release(arena, "1.0.0")).?.version);
}

test "engine store: 1.0.0's projects run on 1.0.1 on Linux and on a Mac, and on 1.0.0 itself on Windows" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    // The pins as they are released, and no folder of anybody's.
    var store: store_mod.Store = .{ .allocator = allocator, .io = io, .dir = null };
    for ([_]struct { on: runtimes.Target, runs: []const u8 }{
        .{ .on = .linux_x86_64, .runs = "1.0.1" },
        .{ .on = .macos_aarch64, .runs = "1.0.1" },
        .{ .on = .windows_x86_64, .runs = "1.0.0" },
    }) |case| {
        store.target = case.on;
        try expectEqualStrings(case.runs, (try store.release(arena_state.allocator(), "1.0.0")).?.version);
    }
}

test "engine store: a Mac is asked for what its CPU has, a name at a time" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    // Every Apple chip a Mac was sold with has the first two, and none the last.
    const has = try store_mod.cpuOf(arena_state.allocator(), io, &.{ "FEAT_LSE", "FEAT_FP16", "FEAT_NO_SUCH_THING" });
    try expectEqualStrings("FEAT_LSE FEAT_FP16", has);
    try expect(store_mod.hasAll(has, &.{"FEAT_FP16"}) and !store_mod.hasAll(has, &.{"FEAT_NO_SUCH_THING"}));
}

test "engine store: until the one that stands in is here, a copy of the project's own version opens it on a CPU it starts on" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    // 1.0.0 was fetched, or kept in the project, before 1.0.1 stood in for it.
    try expectEqual(store_mod.Outcome.fetched, (try fixture.fetch("1.0.0")).outcome);
    try fixture.standIn();
    var store = fixture.store();
    try expectEqualStrings("1.0.1", (try store.locate(arena, null, "1.0.0")).missing.version);
    store.cpu = testing.new_cpu;
    const own = (try store.locate(arena, null, "1.0.0")).ready;
    try expectEqualStrings("1.0.0", own.version);
    // Asked for again, it is here: nothing is downloaded in its place.
    const again = try store.fetch(arena, .{ .fetcher = fixture.net.fetcher(), .version = "1.0.0", .now_seconds = testing.now });
    try expectEqual(store_mod.Outcome.already, again.outcome);
    try expectEqual(1, fixture.net.asked.items.len);

    // A damaged 1.0.1 is in the way of no 1.0.0 that starts.
    const entry = (try store.release(arena, "1.0.0")).?.entry.?;
    const other = try store_mod.programPath(arena, fixture.dir, "1.0.1", entry, testing.target);
    try testing.writeProgram(other, "\x7fELF something else");
    try expectEqualStrings("1.0.0", (try store.locate(arena, null, "1.0.0")).ready.version);
    store.cpu = testing.old_cpu;
    try expectEqualStrings("1.0.1", (try store.locate(arena, null, "1.0.0")).damaged.release.version);

    // Nor does a 1.0.0 that is not the one released open anything.
    store.cpu = testing.new_cpu;
    try testing.writeProgram(own.path, "\x7fELF something else");
    try expectEqualStrings("1.0.1", (try store.locate(arena, null, "1.0.0")).damaged.release.version);

    // Once 1.0.1 is here it runs them, whatever the CPU.
    _ = try store.fetch(arena, .{ .fetcher = fixture.net.fetcher(), .version = "1.0.1", .now_seconds = testing.now });
    try expectEqualStrings("1.0.1", (try store.locate(arena, null, "1.0.0")).ready.version);
}

test "engine store: what a CPU has is read by whole words from Linux's own list" {
    const list =
        "processor\t: 0\nmodel name\t: a CPU with avx9 in its name\n" ++
        "flags\t\t: fpu sse2 avx2 avx512f avx512_vnni\nbugs\t\t: spectre_v1\n" ++
        "processor\t: 1\nflags\t\t: another\n";
    const flags = store_mod.cpuFlags(list);
    try expectEqualStrings("fpu sse2 avx2 avx512f avx512_vnni", flags);
    try expect(store_mod.hasAll(flags, &.{ "avx512f", "fpu", "avx512_vnni" }));
    for ([_][]const u8{ "avx512", "avx9", "another", "spectre_v1" }) |absent| try expect(!store_mod.hasAll(flags, &.{ "fpu", absent }));
    // Nothing to read, as on another system: nothing is said to start.
    try expectEqualStrings("", store_mod.cpuFlags("no such line"));
    try expect(!store_mod.hasAll("", &.{"fpu"}));
}

test "engine store: AVX-512 alone does not make a CPU one that 1.0.0's Linux program runs on" {
    const avx512 = "avx2 avx512f avx512dq avx512ifma avx512cd avx512bw avx512vl avx512vbmi avx512_vbmi2 gfni " ++
        "vaes vpclmulqdq avx512_vnni avx512_bitalg avx512_vpopcntdq";
    for (pins_mod.stand_ins) |stand_in| {
        if (stand_in.target != .linux_x86_64) continue;
        // An Intel CPU, an AMD one before Zen 5, and one since.
        try expect(!store_mod.hasAll(avx512, stand_in.needs));
        try expect(!store_mod.hasAll(avx512 ++ " sse4a", stand_in.needs));
        return expect(store_mod.hasAll(avx512 ++ " sse4a avx_vnni", stand_in.needs));
    }
    return error.NothingStandsInOnLinux;
}

test "engine store: a release that stands in for another is one this zigame carries" {
    for (pins_mod.stand_ins) |stand_in| {
        for ([_][]const u8{ stand_in.version, stand_in.by }) |version| {
            for (pins_mod.versions) |listed| {
                if (std.mem.eql(u8, listed, version)) break;
            } else return error.PinNotCarried;
        }
        try expectEqual(std.math.Order.gt, store_mod.versionOrder(stand_in.by, stand_in.version));
        // Without a need its program would start everywhere, and need no other.
        try expect(stand_in.needs.len > 0);
    }
}

test "engine store: nothing is fetched until asked, then 1.0.0 comes by its digest and is found again" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const store = fixture.store();
    const arena = fixture.arena.allocator();

    const before = try store.locate(arena, null, "1.0.0");
    try expectEqualStrings("1.0.0", before.missing.version);
    try expect(before.missing.entry.?.size > 0);
    _ = try store.releases(arena);
    _ = try store.kept(arena, null);
    _ = try store.patchFor(arena, "1.0.0");
    try expectEqual(0, fixture.net.asked.items.len);
    try expect(!testing.exists(fixture.dir));

    const fetched = try fixture.fetch("1.0.0");
    try expectEqual(store_mod.Outcome.fetched, fetched.outcome);
    // The pin is enough: the list was not asked for.
    try expectEqual(1, fixture.net.asked.items.len);
    try expectEqualStrings("https://example.invalid/v1.0.0/zigame", fixture.net.asked.items[0]);

    const after = try store.locate(arena, null, "1.0.0");
    try expectEqualStrings("1.0.0", after.ready.version);
    try expectEqual(store_mod.Where.person, after.ready.where);
    try expectEqualStrings(fetched.path, after.ready.path);
    // What was fetched can be started as it is.
    if (comptime std.Io.File.Permissions.has_executable_bit) {
        const stat = try std.Io.Dir.cwd().statFile(io, after.ready.path, .{});
        try expect(stat.permissions.toMode() & 0o100 != 0);
    }

    // Asked for again, it is checked again and not downloaded again.
    try expectEqual(store_mod.Outcome.already, (try fixture.fetch("1.0.0")).outcome);
    try expectEqual(1, fixture.net.asked.items.len);
}

test "engine store: a damaged engine is refused, and fetching puts a good one in its place" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const store = fixture.store();
    const arena = fixture.arena.allocator();
    const path = (try fixture.fetch("1.0.0")).path;

    const good = testing.readFile(path).?;
    defer allocator.free(good);
    // The same size, one byte changed.
    const changed = try allocator.dupe(u8, good);
    defer allocator.free(changed);
    changed[changed.len - 1] ^= 1;
    try testing.writeProgram(path, changed);
    const damaged = try store.locate(arena, null, "1.0.0");
    try expectEqualStrings(path, damaged.damaged.path);
    // Cut short, and empty.
    try testing.writeProgram(path, good[0 .. good.len - 1]);
    try expect(try store.locate(arena, null, "1.0.0") == .damaged);
    try testing.writeProgram(path, "");
    try expect(try store.locate(arena, null, "1.0.0") == .damaged);

    try expectEqual(store_mod.Outcome.fetched, (try fixture.fetch("1.0.0")).outcome);
    try expect(try store.locate(arena, null, "1.0.0") == .ready);
}

test "engine store: what arrives is kept only when it is what the release published" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const store = fixture.store();
    const arena = fixture.arena.allocator();
    const right = try testing.programOf("1.0.0", testing.target);
    defer allocator.free(right);

    const other = try allocator.dupe(u8, right);
    defer allocator.free(other);
    other[other.len - 1] ^= 1;
    fixture.net.instead = other;
    try expectEqual(store_mod.Outcome.digest_mismatch, (try fixture.fetch("1.0.0")).outcome);
    fixture.net.instead = right[0 .. right.len - 1];
    try expectEqual(store_mod.Outcome.size_mismatch, (try fixture.fetch("1.0.0")).outcome);
    const long = try std.mem.concat(allocator, u8, &.{ right, "and more" });
    defer allocator.free(long);
    fixture.net.instead = long;
    try expectEqual(store_mod.Outcome.size_mismatch, (try fixture.fetch("1.0.0")).outcome);
    fixture.net.instead = null;
    fixture.net.offline = true;
    try expectEqual(store_mod.Outcome.download_failed, (try fixture.fetch("1.0.0")).outcome);

    // Nothing half written is left, under any name.
    try expect(try store.locate(arena, null, "1.0.0") == .missing);
    try expectEqual(0, (try store.kept(arena, null)).len);
    var dir = try std.Io.Dir.cwd().openDir(io, fixture.dir, .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    try expectEqual(null, try iterator.next(io));
}

test "engine store: a fetch that is stopped keeps nothing" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const store = fixture.store();
    const arena = fixture.arena.allocator();
    var watch: @import("update.zig").Watch = .{};
    watch.cancel();
    const stopped = try store.fetch(arena, .{ .fetcher = fixture.net.fetcher(), .version = "1.0.0", .now_seconds = testing.now, .watch = &watch });
    try expectEqual(store_mod.Outcome.cancelled, stopped.outcome);
    try expect(try store.locate(arena, null, "1.0.0") == .missing);
}

test "engine store: a fix on an older line is learned from the signed list, and offered" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const store = fixture.store();
    const arena = fixture.arena.allocator();
    const list = try testing.listOf(arena, &.{ "1.0.0", "1.0.1", "1.0.2", "1.1.0" }, testing.key_seed, testing.now + 1000);
    defer allocator.free(list);
    fixture.net.list = list;

    // Nothing names 1.0.1 yet.
    try expect(try store.locate(arena, null, "1.0.1") == .unknown);
    try expectEqual(null, try store.patchFor(arena, "1.0.0"));

    try expectEqual(store_mod.Outcome.fetched, (try fixture.fetch("1.0.1")).outcome);
    try expectEqualStrings(list_mod.latest_url, fixture.net.asked.items[0]);
    try expectEqualStrings("https://example.invalid/v1.0.1/zigame", fixture.net.asked.items[1]);
    try expect(try store.locate(arena, null, "1.0.1") == .ready);
    // 1.0.0 is still its own version: the fix is offered, the newest one.
    try expect(try store.locate(arena, null, "1.0.0") == .missing);
    try expectEqualStrings("1.0.2", (try store.patchFor(arena, "1.0.0")).?.version);
    try expectEqual(null, try store.patchFor(arena, "1.0.2"));
    try expectEqual(null, try store.patchFor(arena, "1.1.0"));
    // The pin this zigame carries wins over the list's word on that version.
    try expectEqual(store_mod.Release.From.pinned, (try store.release(arena, "1.0.0")).?.from);

    // With the list gone, the copy beside the engine still vouches for it.
    const kept_list = try std.fs.path.join(arena, &.{ fixture.dir, list_mod.file_name });
    try std.Io.Dir.cwd().deleteFile(io, kept_list);
    try expect(try store.locate(arena, null, "1.0.1") == .ready);
}

test "engine store: a list with a wrong signature, none, or one past its date is refused" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const store = fixture.store();
    const arena = fixture.arena.allocator();

    const other_key = try testing.listOf(arena, &.{"1.0.1"}, testing.key_seed + 1, testing.now + 1000);
    defer allocator.free(other_key);
    fixture.net.list = other_key;
    try expectEqual(store_mod.Outcome.list_refused, (try fixture.fetch("1.0.1")).outcome);

    const good = try testing.listOf(arena, &.{"1.0.1"}, testing.key_seed, testing.now + 1000);
    defer allocator.free(good);
    // One digit of the digest changed after it was signed.
    const changed = try allocator.dupe(u8, good);
    defer allocator.free(changed);
    const at = std.mem.indexOf(u8, changed, "\"sha256\": \"").? + "\"sha256\": \"".len;
    changed[at] = if (changed[at] == '0') '1' else '0';
    fixture.net.list = changed;
    try expectEqual(store_mod.Outcome.list_refused, (try fixture.fetch("1.0.1")).outcome);

    const unsigned_at = std.mem.indexOf(u8, good, "\"signature\"").?;
    const unsigned = try std.fmt.allocPrint(arena, "{s}\"note\": \"\"}}", .{good[0..unsigned_at]});
    fixture.net.list = unsigned;
    try expectEqual(store_mod.Outcome.list_refused, (try fixture.fetch("1.0.1")).outcome);

    const old = try testing.listOf(arena, &.{"1.0.1"}, testing.key_seed, testing.now - 1);
    defer allocator.free(old);
    fixture.net.list = old;
    try expectEqual(store_mod.Outcome.list_expired, (try fixture.fetch("1.0.1")).outcome);

    // Not one of them was kept or led to a program being asked for: only the
    // places a list is looked for were asked, each in its turn.
    try expect(!testing.exists(fixture.dir));
    for (fixture.net.asked.items, 0..) |url, at_ask| try expectEqualStrings(list_mod.places[at_ask % list_mod.places.len], url);
    // A wrong list someone put in the store is not believed either.
    const kept_list = try std.fs.path.join(arena, &.{ fixture.dir, list_mod.file_name });
    try testing.writeFile(kept_list, changed);
    try expect(try store.locate(arena, null, "1.0.1") == .unknown);
}

test "engine store: the list is read from the next place when one is down, altered or out of date" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const good = try testing.listOf(arena, &.{ "1.0.0", "1.0.1" }, testing.key_seed, testing.now + 1000);
    defer allocator.free(good);
    const other_key = try testing.listOf(arena, &.{"1.0.1"}, testing.key_seed + 1, testing.now + 1000);
    defer allocator.free(other_key);
    const old = try testing.listOf(arena, &.{"1.0.1"}, testing.key_seed, testing.now - 1);
    defer allocator.free(old);
    // One that is good and does not name the release yet.
    const without = try testing.listOf(arena, &.{"1.0.0"}, testing.key_seed, testing.now + 500);
    defer allocator.free(without);
    for ([_][]const u8{ "", other_key, old, "<html>down for maintenance</html>", without }) |first| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        fixture.net.list = first;
        fixture.net.channel_list = good;
        try expectEqual(store_mod.Outcome.fetched, (try fixture.fetch("1.0.1")).outcome);
        try expectEqual(3, fixture.net.asked.items.len);
        try expectEqualStrings(list_mod.latest_url, fixture.net.asked.items[0]);
        try expectEqualStrings(list_mod.channel_url, fixture.net.asked.items[1]);
        try expectEqualStrings("https://example.invalid/v1.0.1/zigame", fixture.net.asked.items[2]);
    }
}

test "engine store: a place is given seconds for the list, the program its half hour, and a stop ends both" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const store = fixture.store();
    const arena = fixture.arena.allocator();
    const list = try testing.listOf(arena, &.{"1.0.1"}, testing.key_seed, testing.now + 1000);
    defer allocator.free(list);
    fixture.net.channel_list = list;

    // Stopped before it began: no place is asked.
    var watch: @import("update.zig").Watch = .{};
    watch.cancel();
    const stopped = try store.fetch(arena, .{ .fetcher = fixture.net.fetcher(), .version = "1.0.1", .now_seconds = testing.now, .watch = &watch });
    try expectEqual(store_mod.Outcome.cancelled, stopped.outcome);
    try expectEqual(0, fixture.net.asked.items.len);

    watch = .{};
    const fetched = try store.fetch(arena, .{ .fetcher = fixture.net.fetcher(), .version = "1.0.1", .now_seconds = testing.now, .watch = &watch });
    try expectEqual(store_mod.Outcome.fetched, fetched.outcome);
    // Both places of the list, then the program.
    try expectEqual(3, fixture.net.limits.items.len);
    for (fixture.net.limits.items, [_]?u32{ store_mod.list_budget_ms, store_mod.list_budget_ms, null }) |limits, budget| {
        try expectEqual(budget, limits.budget_ms);
        try expect(limits.watch == &watch);
    }
    try expect(store_mod.list_budget_ms <= 30 * 1000);
}

test "engine store: a kept list past its date fetches nothing, and what it brought stays" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const store = fixture.store();
    const arena = fixture.arena.allocator();
    const list = try testing.listOf(arena, &.{ "1.0.1", "1.0.2" }, testing.key_seed, testing.now + 1000);
    defer allocator.free(list);
    fixture.net.list = list;
    try expectEqual(store_mod.Outcome.fetched, (try fixture.fetch("1.0.1")).outcome);
    // It is kept, and names 1.0.2 as well. Nobody signed another since.
    try expect(try store.locate(arena, null, "1.0.2") == .missing);
    for ([_]bool{ false, true }, [_]store_mod.Outcome{ .list_expired, .list_unreachable }) |offline, outcome| {
        fixture.net.offline = offline;
        const late = try store.fetch(arena, .{ .fetcher = fixture.net.fetcher(), .version = "1.0.2", .now_seconds = testing.now + 2000 });
        try expectEqual(outcome, late.outcome);
    }
    for (fixture.net.asked.items) |url| try expect(std.mem.indexOf(u8, url, "/v1.0.2/") == null);
    try expect(try store.locate(arena, null, "1.0.1") == .ready);
}

test "engine store: a release's file that was replaced is asked for again once the list says so" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const store = fixture.store();
    const arena = fixture.arena.allocator();
    const list = try testing.listOf(arena, &.{"1.0.1"}, testing.key_seed, testing.now + 1000);
    defer allocator.free(list);
    fixture.net.list = list;
    const earlier = try fixture.fetch("1.0.1");
    try expectEqual(store_mod.Outcome.fetched, earlier.outcome);

    // Signed after that list was made, as the Mac files can be: other bytes, and a later list.
    const again = "\x7fELF signed after the list was made";
    var releases = [_]list_mod.Release{.{ .version = "1.0.1", .targets = .initFill(null) }};
    releases[0].targets.set(testing.target, try testing.entryFor(arena, "1.0.1", again));
    const later = try list_mod.render(allocator, &releases, testing.now + 2000, try update_testing.testKey(testing.key_seed));
    defer allocator.free(later);
    fixture.net.list = later;
    fixture.net.instead = again;
    try expectEqual(store_mod.Outcome.refreshed, try store.refreshList(arena, .{ .fetcher = fixture.net.fetcher(), .version = "", .now_seconds = testing.now }));
    try expect(try store.locate(arena, null, "1.0.1") == .missing);
    const fetched = try fixture.fetch("1.0.1");
    try expectEqual(store_mod.Outcome.fetched, fetched.outcome);
    try expect(!std.mem.eql(u8, earlier.path, fetched.path));
    try expectEqualStrings(fetched.path, (try store.locate(arena, null, "1.0.1")).ready.path);
    // Nothing in the store is ever deleted by zigame.
    try expect(testing.exists(earlier.path));
}

test "engine store: a list longer than any that is published is not read to its end" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const list = try testing.listOf(arena, &.{"1.0.1"}, testing.key_seed, testing.now + 1000);
    defer allocator.free(list);
    // Signed, and good at any length: blanks are no part of what was signed.
    const long = try allocator.alloc(u8, list_mod.max_bytes + 1);
    defer allocator.free(long);
    @memset(long, ' ');
    @memcpy(long[0..list.len], list);
    fixture.net.list = long;
    try expectEqual(store_mod.Outcome.list_refused, (try fixture.fetch("1.0.1")).outcome);
    try expect(!testing.exists(fixture.dir));
    fixture.net.list = long[0..list_mod.max_bytes];
    try expectEqual(store_mod.Outcome.fetched, (try fixture.fetch("1.0.1")).outcome);
}

test "engine store: when no place has a good list, the answer is the worst that was found" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const other_key = try testing.listOf(arena, &.{"1.0.1"}, testing.key_seed + 1, testing.now + 1000);
    defer allocator.free(other_key);
    const old = try testing.listOf(arena, &.{"1.0.1"}, testing.key_seed, testing.now - 1);
    defer allocator.free(old);
    const cases = [_]struct { []const u8, []const u8, store_mod.Outcome }{
        .{ "", "", .list_unreachable },
        .{ old, "", .list_expired },
        .{ "", old, .list_expired },
        .{ old, other_key, .list_refused },
        .{ other_key, "", .list_refused },
    };
    for (cases) |case| {
        fixture.net.list = case[0];
        fixture.net.channel_list = case[1];
        try expectEqual(case[2], (try fixture.fetch("1.0.1")).outcome);
    }
    try expect(!testing.exists(fixture.dir));
}

test "engine store: asked for the list alone, every place is read and the one made last is kept" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const store = fixture.store();
    const arena = fixture.arena.allocator();
    const newer = try testing.listOf(arena, &.{ "1.0.1", "1.0.2" }, testing.key_seed, testing.now + 2000);
    defer allocator.free(newer);
    const older = try testing.listOf(arena, &.{"1.0.1"}, testing.key_seed, testing.now + 1000);
    defer allocator.free(older);
    fixture.net.list = older;
    fixture.net.channel_list = newer;
    try expectEqual(store_mod.Outcome.refreshed, try store.refreshList(arena, .{ .fetcher = fixture.net.fetcher(), .version = "", .now_seconds = testing.now }));
    try expectEqual(list_mod.places.len, fixture.net.asked.items.len);
    try expectEqualStrings("1.0.2", (try store.patchFor(arena, "1.0.0")).?.version);
}

test "engine store: the editor's own update list and the list of releases are never taken for each other" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const publish = @import("update_engine_publish.zig");
    const public = try update_testing.testPublic(testing.key_seed);
    const key = try update_testing.testKey(testing.key_seed);
    const update_list = try publish.renderList(allocator, "1.2.0", "", &.{.{ .kind = .linux_folder, .url = "https://example.invalid/x", .size = 3, .sha256 = &@as([64]u8, @splat('a')) }}, key, testing.now);
    defer allocator.free(update_list);
    try std.testing.expectError(error.NotAList, list_mod.open(arena, update_list, &public));

    const releases = try testing.listOf(arena, &.{"1.0.1"}, testing.key_seed, testing.now);
    defer allocator.free(releases);
    try std.testing.expectError(error.NotAManifest, @import("update.zig").parseManifest(allocator, releases));
    _ = try list_mod.open(arena, releases, &public);
}

test "engine store: an older list served again does not hide a release already known" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const store = fixture.store();
    const arena = fixture.arena.allocator();
    const newer = try testing.listOf(arena, &.{ "1.0.1", "1.0.2" }, testing.key_seed, testing.now + 2000);
    defer allocator.free(newer);
    const older = try testing.listOf(arena, &.{"1.0.1"}, testing.key_seed, testing.now + 1000);
    defer allocator.free(older);
    fixture.net.list = newer;
    _ = try store.refreshList(arena, .{ .fetcher = fixture.net.fetcher(), .version = "", .now_seconds = testing.now });
    fixture.net.list = older;
    _ = try store.refreshList(arena, .{ .fetcher = fixture.net.fetcher(), .version = "", .now_seconds = testing.now });
    try expectEqualStrings("1.0.2", (try store.patchFor(arena, "1.0.0")).?.version);
}

test "engine store: a version that is a path, or no version, is nobody's" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const store = fixture.store();
    const arena = fixture.arena.allocator();
    for ([_][]const u8{ "", "../../1.0.0", "1.0", "1.0.0/../x", "latest", "1.0.0+build" }) |text| {
        try expect(try store.locate(arena, null, text) == .unknown);
        try expectEqual(store_mod.Outcome.unknown_version, (try fixture.fetch(text)).outcome);
    }
    try expectEqual(0, fixture.net.asked.items.len);
}
