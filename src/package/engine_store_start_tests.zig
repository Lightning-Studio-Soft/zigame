//! Tests for a project running on the version it names
//! (`engine_store_start.zig`): what opens here, what is started instead, and
//! that nothing is fetched, written or started twice on the way. The engines
//! are small programs a temp folder holds.
const std = @import("std");
const builtin = @import("builtin");
const start_mod = @import("engine_store_start.zig");
const store_mod = @import("engine_store.zig");
const testing = @import("engine_store_testing.zig");
const stand_in = @import("../util/stand_in_testing.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A project folder naming a version, and what a 1.2.0 release decides for it.
const Bench = struct {
    fixture: testing.Fixture = undefined,

    fn project(self: *Bench, engine: []const u8) ![]const u8 {
        const arena = self.fixture.arena.allocator();
        const root = try std.fs.path.join(arena, &.{ self.fixture.sandbox.path(), "game" });
        const manifest = try std.fs.path.join(arena, &.{ root, "project.json" });
        try testing.writeFile(manifest, try std.fmt.allocPrint(arena, "{{\"name\":\"Game\",\"engine\":\"{s}\"}}", .{engine}));
        return root;
    }

    fn decide(self: *Bench, root: []const u8, change: struct { this_engine: bool = false, started: bool = false, released: bool = true }) !start_mod.Decision {
        const store = self.fixture.store();
        return start_mod.decide(self.fixture.arena.allocator(), &store, .{
            .dir = root,
            .ours = "1.2.0",
            .this_engine = change.this_engine,
            .started = change.started,
            .released = change.released,
        });
    }
};

test "engine start: only an older released version is somebody else's to open" {
    var bench: Bench = .{};
    try bench.fixture.init();
    defer bench.fixture.deinit();
    const Reason = start_mod.Reason;
    const cases = [_]struct { engine: []const u8, reason: Reason, said: bool }{
        .{ .engine = "1.2.0", .reason = .same, .said = false },
        .{ .engine = "1.3.0", .reason = .newer_project, .said = false },
        .{ .engine = "0.9.0", .reason = .never_released, .said = true },
        .{ .engine = "somewhen", .reason = .no_version, .said = false },
        .{ .engine = "", .reason = .no_version, .said = false },
    };
    for (cases) |case| {
        const decision = try bench.decide(try bench.project(case.engine), .{});
        errdefer std.debug.print("\"{s}\": {any}\n", .{ case.engine, decision });
        try expectEqual(case.reason, decision.here.reason);
        var buffer: [256]u8 = undefined;
        const said = start_mod.note(decision.here, "1.2.0", &buffer);
        try expectEqual(case.said, said != null);
        if (said) |text| try expect(std.mem.indexOf(u8, text, case.engine) != null);
    }
    // A folder with no project at all.
    try expectEqual(Reason.no_version, (try bench.decide(bench.fixture.sandbox.path(), .{})).here.reason);

    const root = try bench.project("1.0.0");
    const missing = (try bench.decide(root, .{})).missing;
    try expectEqualStrings("1.0.0", missing.release.version);
    try expect(missing.bytes() > 0);
    // The person's word for this one time, a started engine, a development build.
    try expectEqual(Reason.asked, (try bench.decide(root, .{ .this_engine = true })).here.reason);
    try expectEqual(Reason.started, (try bench.decide(root, .{ .started = true })).here.reason);
    const development = (try bench.decide(root, .{ .released = false })).here;
    try expectEqual(Reason.development, development.reason);
    var buffer: [256]u8 = undefined;
    try expect(std.mem.indexOf(u8, start_mod.note(development, "1.2.0", &buffer).?, "development build") != null);
    // This test program is no release.
    try expect(!start_mod.released);
    // Not one request was made to decide any of it.
    try expectEqual(0, bench.fixture.net.asked.items.len);
}

test "engine start: once fetched the version is started, a damaged one never, and the project keeps every byte" {
    var bench: Bench = .{};
    try bench.fixture.init();
    defer bench.fixture.deinit();
    const root = try bench.project("1.0.0");
    const before = try testing.treeDigest(root);
    try expect(try bench.decide(root, .{}) == .missing);
    try expectEqual(store_mod.Outcome.fetched, (try bench.fixture.fetch("1.0.0")).outcome);
    const engine = (try bench.decide(root, .{})).start;
    try expectEqualStrings("1.0.0", engine.version);
    try expect(std.fs.path.isAbsolute(engine.path));
    _ = try bench.decide(root, .{ .this_engine = true });

    try testing.writeProgram(engine.path, "\x7fELF something else");
    const damaged = (try bench.decide(root, .{})).damaged;
    try expectEqualStrings(engine.path, damaged.path);
    try expectEqualStrings(&before, &try testing.treeDigest(root));
}

test "engine start: the version asked for is the project's, never a newer fix by itself" {
    var bench: Bench = .{};
    try bench.fixture.init();
    defer bench.fixture.deinit();
    const arena = bench.fixture.arena.allocator();
    const list = try testing.listOf(arena, &.{"1.0.1"}, testing.key_seed, testing.now + 100);
    defer allocator.free(list);
    bench.fixture.net.list = list;
    try expectEqual(store_mod.Outcome.fetched, (try bench.fixture.fetch("1.0.1")).outcome);
    // 1.0.1 is here and 1.0.0 is not: 1.0.1 is offered beside it, not taken.
    const missing = (try bench.decide(try bench.project("1.0.0"), .{})).missing;
    try expectEqualStrings("1.0.0", missing.release.version);
    try expectEqualStrings("1.0.1", missing.patch.?.version);
    try expectEqualStrings("1.0.1", (try bench.decide(try bench.project("1.0.1"), .{})).start.version);
}

test "engine start: a project whose version does not start on every computer says why another runs it" {
    var bench: Bench = .{};
    try bench.fixture.init();
    defer bench.fixture.deinit();
    const arena = bench.fixture.arena.allocator();
    try bench.fixture.standIn();
    const store = bench.fixture.store();
    const root = try bench.project("1.0.0");
    const before = try testing.treeDigest(root);
    const request: start_mod.Request = .{ .dir = root, .ours = "1.2.0", .released = true };
    const missing = (try start_mod.decide(arena, &store, request)).missing;
    try expectEqualStrings("1.0.0", missing.named);
    try expectEqualStrings("1.0.1", missing.release.version);
    // It is what runs, so it is not offered as a fix too.
    try expect(missing.patch == null);
    const said = (try start_mod.standInNote(arena, missing.named, missing.release.version)).?;
    try expect(std.mem.indexOf(u8, said, "names zigame 1.0.0") != null and std.mem.indexOf(u8, said, "1.0.1 is the same version") != null);
    try expect(try start_mod.standInNote(arena, "1.0.1", "1.0.1") == null);

    try expectEqual(store_mod.Outcome.fetched, (try store.fetch(arena, .{ .fetcher = bench.fixture.net.fetcher(), .version = "1.0.0", .now_seconds = testing.now })).outcome);
    try expectEqualStrings("1.0.1", (try start_mod.decide(arena, &store, request)).start.version);
    try expectEqualStrings(&before, &try testing.treeDigest(root));
}

test "engine start: the mark means the process it was made for, so a started engine never starts another" {
    var environ: std.process.Environ.Map = .init(allocator);
    defer environ.deinit();
    try expect(!start_mod.startedByZigame(&environ));
    var buffer: [20]u8 = undefined;
    for ([_]struct { id: u64, started: bool }{
        // Replaced by the engine, or spawned and waited for.
        .{ .id = start_mod.ownId(), .started = true },
        .{ .id = start_mod.parentId().?, .started = true },
        // A command run later in a shell that inherited the mark.
        .{ .id = start_mod.ownId() + 1_000_000_000, .started = false },
        .{ .id = 0, .started = false },
    }) |case| {
        try environ.put(start_mod.launch_env, try std.fmt.bufPrint(&buffer, "{d}", .{case.id}));
        try expectEqual(case.started, start_mod.startedByZigame(&environ));
    }
    try environ.put(start_mod.launch_env, "1.0.0");
    try expect(!start_mod.startedByZigame(&environ));
}

test "engine start: the engine gets the same arguments and the mark, and its exit code comes back" {
    var fixture: testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    var environ = try std.testing.environ.createMap(allocator);
    defer environ.deinit();
    const heard = try std.fs.path.join(arena, &.{ fixture.sandbox.path(), "heard.txt" });
    try environ.put("HEARD", heard);

    // A program this machine can start: a script, or on Windows its own cmd.exe.
    const windows = builtin.os.tag == .windows;
    const program: []const u8 = if (windows) blk: {
        const cmd = try std.fs.path.join(arena, &.{ environ.get("SystemRoot").?, "System32", "cmd.exe" });
        break :blk try std.Io.Dir.cwd().readFileAlloc(io, cmd, arena, .limited(8 << 20));
    } else
        \\#!/bin/sh
        \\for word in "$@"; do printf '%s\n' "$word" >> "$HEARD"; done
        \\printf 'mark %s\n' "$ZIGAME_ENGINE_LAUNCH" >> "$HEARD"
        \\exit 7
        \\
    ;
    const pins = [_][]const u8{try testing.pinFor(arena, "1.0.0", testing.own_target, program)};
    var store = fixture.store();
    store.pins = &pins;
    store.target = testing.own_target;
    const entry = (try store.release(arena, "1.0.0")).?.entry.?;
    try testing.writeProgram(try store_mod.programPath(arena, fixture.dir, "1.0.0", entry, testing.own_target), program);
    const engine = (try store.locate(arena, null, "1.0.0")).ready;

    const words: []const []const u8 = if (windows) &.{ "zigame", "/c", "exit 7" } else &.{ "zigame", "check", "./my game", "--json", "" };
    const code = try start_mod.startEngine(.{
        .allocator = allocator,
        .io = io,
        .program = engine.path,
        .argv = words,
        .environ = &environ,
        .how = .wait,
    });
    try expectEqual(7, code);
    if (windows) return;
    const told = testing.readFile(heard).?;
    defer allocator.free(told);
    try expectEqualStrings(try std.fmt.allocPrint(arena, "check\n./my game\n--json\n\nmark {d}\n", .{start_mod.ownId()}), told);
}

test "engine start: on Windows the engine ends with the zigame that waits for it, and what the engine started lives on" {
    // Elsewhere that zigame became the engine.
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var tied = try start_mod.spawnTied(io, .{
        .argv = &.{ try stand_in.path(arena.allocator(), io), "leaver" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    // Taken from the child, whose `wait` would close them.
    const input = tied.child.stdin.?;
    tied.child.stdin = null;
    const output = tied.child.stdout.?;
    tied.child.stdout = null;
    defer output.close(io);
    var buffer: [64]u8 = undefined;
    var said = buffer[0..try output.readStreaming(io, &.{&buffer})];
    {
        // What it started ends once its input does, however the test ends.
        defer input.close(io);
        defer tied.child.kill(io);
        try expectEqualStrings("started\n", said);
        // What the system does for a process that is killed: it closes its
        // handles, the job's among them.
        if (tied.tree.job) |job| std.os.windows.CloseHandle(job);
        tied.tree = .{};
        // One that goes on says so after a while, before the other does.
        _ = try tied.child.wait(io);
    }
    said = buffer[0..try output.readStreaming(io, &.{&buffer})];
    try expectEqualStrings("lived on\n", said);
    try std.testing.expectError(error.EndOfStream, output.readStreaming(io, &.{&buffer}));
}

test "engine start: an engine that cannot be started says so" {
    var fixture: testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    var environ: std.process.Environ.Map = .init(allocator);
    defer environ.deinit();
    const nothing = try std.fs.path.join(arena, &.{ fixture.sandbox.path(), "zigame" });
    const started = start_mod.startEngine(.{ .allocator = allocator, .io = io, .program = nothing, .argv = &.{ "zigame", "check" }, .environ = &environ, .how = .wait });
    try std.testing.expectError(error.NotStarted, started);
}

test "engine start: the zigame that stands in for the project's version opens it itself" {
    var fixture: testing.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.standIn();
    const arena = fixture.arena.allocator();
    const root = try std.fs.path.join(arena, &.{ fixture.sandbox.path(), "game" });
    try testing.writeFile(try std.fs.path.join(arena, &.{ root, "project.json" }), "{\"name\":\"Game\",\"engine\":\"1.0.0\"}");
    const store = fixture.store();
    const here = (try start_mod.decide(arena, &store, .{ .dir = root, .ours = "1.0.1", .released = true })).here;
    try expectEqual(start_mod.Reason.same, here.reason);
    // A newer one does not start a damaged one, and still knows the name.
    const entry = (try store.release(arena, "1.0.0")).?.entry.?;
    try testing.writeProgram(try store_mod.programPath(arena, fixture.dir, "1.0.1", entry, testing.target), "\x7fELF something else");
    const damaged = (try start_mod.decide(arena, &store, .{ .dir = root, .ours = "1.2.0", .released = true })).damaged;
    try expectEqualStrings("1.0.1", damaged.release.version);
    try expectEqualStrings("1.0.0", damaged.named);
}
