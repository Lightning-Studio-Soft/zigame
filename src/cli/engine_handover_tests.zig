//! Tests for a command on an older project (`engine_handover.zig`): the
//! project's version runs it with the same words and ends it with the same
//! code, and one that is not here is said, never fetched.
const std = @import("std");
const builtin = @import("builtin");
const args_mod = @import("args.zig");
const engine_handover = @import("engine_handover.zig");
const engine_store = @import("../package/engine_store.zig");
const engine_start = @import("../package/engine_store_start.zig");
const testing = @import("../package/engine_store_testing.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Bench = struct {
    fixture: testing.Fixture = undefined,
    store: engine_store.Store = undefined,
    pins: [1][]const u8 = undefined,
    environ: std.process.Environ.Map = undefined,
    said: std.Io.Writer.Allocating = undefined,
    root: []const u8 = undefined,
    started: usize = 0,

    /// 1.0.0 is a program this machine can start: it writes down its words and
    /// ends with 7. `words` is what cmd.exe would do the same with.
    fn init(self: *Bench) !void {
        self.* = .{};
        try self.fixture.init();
        errdefer self.fixture.deinit();
        const arena = self.fixture.arena.allocator();
        self.environ = try std.testing.environ.createMap(allocator);
        errdefer self.environ.deinit();
        _ = self.environ.swapRemove(engine_start.this_engine_env);
        _ = self.environ.swapRemove(engine_start.launch_env);
        try self.environ.put("HEARD", try self.path("heard.txt"));
        self.root = try self.path("game");
        try testing.writeFile(try self.path("game/project.json"), "{\"name\":\"Game\",\"engine\":\"1.0.0\"}");
        const program: []const u8 = if (builtin.os.tag == .windows) blk: {
            const cmd = try std.fs.path.join(arena, &.{ self.environ.get("SystemRoot").?, "System32", "cmd.exe" });
            break :blk try std.Io.Dir.cwd().readFileAlloc(std.testing.io, cmd, arena, .limited(8 << 20));
        } else "#!/bin/sh\nfor word in \"$@\"; do printf '%s\\n' \"$word\" >> \"$HEARD\"; done\nexit 7\n";
        self.pins = .{try testing.pinFor(arena, "1.0.0", testing.own_target, program)};
        self.store = self.fixture.store();
        self.store.pins = &self.pins;
        self.store.target = testing.own_target;
        self.said = .init(allocator);
        const entry = (try self.store.release(arena, "1.0.0")).?.entry.?;
        try testing.writeProgram(try engine_store.programPath(arena, self.fixture.dir, "1.0.0", entry, testing.own_target), program);
    }

    fn deinit(self: *Bench) void {
        self.said.deinit();
        self.environ.deinit();
        self.fixture.deinit();
    }

    fn path(self: *Bench, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.fixture.arena.allocator(), &.{ self.fixture.sandbox.path(), name });
    }

    fn run(self: *Bench, words: []const []const u8) !?u8 {
        self.said.clearRetainingCapacity();
        const invocation = try args_mod.parse(words);
        const argv = try std.mem.concat(self.fixture.arena.allocator(), []const u8, &.{ &.{"zigame"}, if (builtin.os.tag == .windows) &.{ "/c", "exit 7" } else words });
        return engine_handover.handOver(.{
            .allocator = allocator,
            .arena = self.fixture.arena.allocator(),
            .store = &self.store,
            .argv = argv,
            .environ = &self.environ,
            .this_engine = engine_handover.asksForThisEngine(invocation, &self.environ),
            .released = true,
            .ours = "1.2.0",
            .how = .wait,
            .before = .{ .ctx = self, .call = countStart },
        }, engine_handover.projectOf(invocation).?, words, &self.said.writer);
    }

    fn countStart(ctx: *anyopaque) void {
        const self: *Bench = @ptrCast(@alignCast(ctx));
        self.started += 1;
    }

    fn expectSaid(self: *Bench, wanted: []const u8) !void {
        if (std.mem.indexOf(u8, self.said.written(), wanted) != null) return;
        std.debug.print("\"{s}\" is not in:\n{s}\n", .{ wanted, self.said.written() });
        return error.NotSaid;
    }
};

test "engine_handover: a command on an older project runs in its version, same words and same exit code" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const before = try testing.treeDigest(bench.root);
    try expectEqual(7, try bench.run(&.{ "check", bench.root, "--json" }));
    try expectEqual(1, bench.started);
    // The answer is the engine's alone: nothing is said over it.
    try expectEqualStrings("", bench.said.written());
    if (builtin.os.tag != .windows) {
        const heard = testing.readFile(try bench.path("heard.txt")).?;
        defer allocator.free(heard);
        try expectEqualStrings(try std.fmt.allocPrint(bench.fixture.arena.allocator(), "check\n{s}\n--json\n", .{bench.root}), heard);
    }
    try expectEqualStrings(&before, &try testing.treeDigest(bench.root));
    try expectEqual(0, bench.fixture.net.asked.items.len);
}

test "engine_handover: --this-engine, its variable and a zigame that was started open it here" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    try expectEqual(null, try bench.run(&.{ "check", bench.root, "--this-engine" }));
    try bench.environ.put(engine_start.this_engine_env, "1");
    try expectEqual(null, try bench.run(&.{ "check", bench.root }));
    _ = bench.environ.swapRemove(engine_start.this_engine_env);
    var id: [20]u8 = undefined;
    try bench.environ.put(engine_start.launch_env, try std.fmt.bufPrint(&id, "{d}", .{engine_start.ownId()}));
    try expectEqual(null, try bench.run(&.{ "check", bench.root }));
    try expectEqual(0, bench.started);
}

test "engine_handover: a version that is not here, or is damaged, is said and not started" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const arena = bench.fixture.arena.allocator();
    const entry = (try bench.store.release(arena, "1.0.0")).?.entry.?;
    const program = try engine_store.programPath(arena, bench.fixture.dir, "1.0.0", entry, testing.own_target);
    try testing.writeProgram(program, "#!/bin/sh\nexit 0\n");
    try expectEqual(1, try bench.run(&.{ "check", bench.root }));
    try bench.expectSaid("not the one that was released");
    try bench.expectSaid("zigame engine fetch 1.0.0");
    // Refused, and left where it is.
    const kept = testing.readFile(program).?;
    allocator.free(kept);

    bench.store.dir = try bench.path("nothing here");
    try expectEqual(1, try bench.run(&.{ "check", bench.root }));
    try bench.expectSaid("runs on zigame 1.0.0, which is not on this computer");
    try bench.expectSaid("zigame engine fetch 1.0.0");
    try bench.expectSaid("open it in zigame 1.2.0 this time:  add --this-engine");
    try expectEqual(0, bench.started);
    try expectEqual(0, bench.fixture.net.asked.items.len);
}

test "engine_handover: a command its version doesn't have is not passed on: it says when it came, and the two ways to use it" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const arena = bench.fixture.arena.allocator();
    const before = try testing.treeDigest(bench.root);
    try expectEqual(1, try bench.run(&.{ "checkpoint", bench.root, "before the boss" }));
    try expectEqualStrings(try std.fmt.allocPrint(arena,
        \\zigame: `checkpoint` came with zigame 1.1.0, and this project runs on 1.0.0
        \\  move the project to this zigame:  zigame upgrade {s}
        \\  use this zigame this time:        add --this-engine
        \\
    , .{bench.root}), bench.said.written());
    try expectEqual(1, try bench.run(&.{ "scene", bench.root, "read" }));
    try bench.expectSaid("zigame: `scene read` came with zigame 1.1.0");
    try expectEqual(1, try bench.run(&.{ "rumble", bench.root, "--left", "0.5" }));
    try bench.expectSaid("zigame: `rumble --left` came with zigame 1.1.0");
    try expectEqual(0, bench.started);

    // What 1.0.0 has is its to run, and this zigame runs the rest when asked to.
    try expectEqual(7, try bench.run(&.{ "scene", bench.root, "ls" }));
    try expectEqual(7, try bench.run(&.{ "rumble", bench.root, "--low", "0.5" }));
    try expectEqualStrings("", bench.said.written());
    try expectEqual(null, try bench.run(&.{ "checkpoint", bench.root, "before the boss", "--this-engine" }));
    try expectEqual(2, bench.started);
    try expectEqualStrings(&before, &try testing.treeDigest(bench.root));
}

test "engine_handover: a command its version doesn't have is worth no download, and the folder is one to paste" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const arena = bench.fixture.arena.allocator();
    bench.store.dir = try bench.path("nothing here");
    bench.root = try bench.path("my game");
    try testing.writeFile(try bench.path("my game/project.json"), "{\"name\":\"Game\",\"engine\":\"1.0.0\"}");
    try expectEqual(1, try bench.run(&.{ "checkpoint", bench.root, "before the boss" }));
    try bench.expectSaid("`checkpoint` came with zigame 1.1.0, and this project runs on 1.0.0\n");
    try bench.expectSaid(try std.fmt.allocPrint(arena, "zigame upgrade \"{s}\"\n", .{bench.root}));
    try expect(std.mem.indexOf(u8, bench.said.written(), "engine fetch") == null);

    // 1.0.1 runs it here, and has no such command either.
    bench.store.stand_ins = comptime testing.standInOn(testing.own_target);
    bench.store.pins = &.{ bench.pins[0], try testing.pinFor(arena, "1.0.1", testing.own_target, "a program") };
    try expectEqual(1, try bench.run(&.{ "checkpoint", bench.root, "before the boss" }));
    try bench.expectSaid("`checkpoint` came with zigame 1.1.0, and this project runs on 1.0.1\n");
    try bench.expectSaid("This project names zigame 1.0.0");
    try expectEqual(0, bench.started);
    try expectEqual(0, bench.fixture.net.asked.items.len);
}

test "engine_handover: a command that a pre-release did not have yet is not passed on to it, nor is that one worth a download" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const arena = bench.fixture.arena.allocator();
    // As the signed list of every release names it: with a program.
    bench.store.pins = &.{ bench.pins[0], try testing.pinFor(arena, "1.1.0-rc.1", testing.own_target, "a program") };
    try testing.writeFile(try bench.path("game/project.json"), "{\"name\":\"Game\",\"engine\":\"1.1.0-rc.1\"}");
    try expectEqual(1, try bench.run(&.{ "checkpoint", bench.root, "before the boss" }));
    try bench.expectSaid("`checkpoint` came with zigame 1.1.0, and this project runs on 1.1.0-rc.1\n");
    try expect(std.mem.indexOf(u8, bench.said.written(), "engine fetch") == null);
    // What it had is its to run.
    try expectEqual(1, try bench.run(&.{ "scene", bench.root, "read" }));
    try bench.expectSaid("runs on zigame 1.1.0-rc.1, which is not on this computer");
    try expectEqual(0, bench.started);
}

test "engine_handover: where another version runs the project's own, the words say which and why, and its own still starts where it can" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const arena = bench.fixture.arena.allocator();
    const program = try testing.programOf("1.0.1", testing.own_target);
    defer allocator.free(program);
    bench.store.stand_ins = comptime testing.standInOn(testing.own_target);
    bench.store.pins = &.{ bench.pins[0], try testing.pinFor(arena, "1.0.1", testing.own_target, program) };
    try expectEqual(1, try bench.run(&.{ "check", bench.root }));
    try bench.expectSaid("runs on zigame 1.0.1, which is not on this computer");
    try bench.expectSaid("This project names zigame 1.0.0");
    try bench.expectSaid("zigame engine fetch 1.0.1");

    const entry = (try bench.store.release(arena, "1.0.0")).?.entry.?;
    try testing.writeProgram(try engine_store.programPath(arena, bench.fixture.dir, "1.0.1", entry, testing.own_target), "something else");
    try expectEqual(1, try bench.run(&.{ "check", bench.root }));
    try bench.expectSaid("runs on zigame 1.0.1, and the copy on this computer is not the one that was released");
    try bench.expectSaid("This project names zigame 1.0.0");
    try bench.expectSaid("zigame engine fetch 1.0.1");
    try expectEqual(0, bench.started);

    bench.store.cpu = testing.new_cpu;
    try expectEqual(7, try bench.run(&.{ "check", bench.root }));
    try expectEqual(1, bench.started);
    try expectEqual(0, bench.fixture.net.asked.items.len);
}

test "engine_handover: the commands about zigame itself are never handed over" {
    const dir_of = struct {
        fn of(words: []const []const u8) !?[]const u8 {
            return engine_handover.projectOf(try args_mod.parse(words));
        }
    }.of;
    for ([_][]const []const u8{
        &.{},                &.{ "editor", "game" },  &.{ "new", "game" }, &.{"runtimes"}, &.{ "engine", "ls", "game" },
        &.{ "trust", "ls" }, &.{ "update", "check" }, &.{"version"},       &.{"--help"},
    }) |words| try expectEqual(null, try dir_of(words));
    // Nor is this one: an older project gets its first history here, or nowhere.
    try expectEqual(null, try dir_of(&.{ "start-history", "game" }));
    try expectEqualStrings("game", (try dir_of(&.{ "run", "game" })).?);
    try expectEqualStrings("game", (try dir_of(&.{ "mcp", "game" })).?);
    try expectEqualStrings("game", (try dir_of(&.{ "net", "host", "game" })).?);
    try expectEqualStrings("game", (try dir_of(&.{ "animation", "game", "states", "3" })).?);
    try expectEqualStrings("game", (try dir_of(&.{ "limbs", "game" })).?);
    try expectEqualStrings("game", (try dir_of(&.{ "nav", "game", "report" })).?);
    try expectEqualStrings("game", (try dir_of(&.{ "timeline", "game", "ls" })).?);
    // Standing in the project.
    try expectEqualStrings(".", (try dir_of(&.{"history"})).?);
    try expectEqualStrings(".", (try dir_of(&.{ "packages", "ls" })).?);
}
