//! **What a take of an upgrade takes, and what it leaves alone**: a game that
//! somebody plays in the copy, a scene that is open, and what zigame and other
//! programs write into both folders by themselves (`upgrade_ops.zig`, take).
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const migrate = @import("../project/upgrade_migrate.zig");
const renamed_fixture = @import("../ecs/renamed_fixture.zig");
const common = @import("upgrade_ops_tests.zig");
const take_mod = @import("upgrade_ops_take.zig");

const allocator = std.testing.allocator;
const Allocator = std.mem.Allocator;
const Bench = common.Bench;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectSays = common.expectSays;
const write = common.write;
const read = common.read;

/// The answer to `action`, in `arena`.
fn ask(arena: Allocator, bench: *Bench, action: @FieldType(api.UpgradeRequest, "action")) ![]const u8 {
    const said = try bench.call(.{ .action = action });
    defer allocator.free(said);
    return arena.dupe(u8, said);
}

/// What the upgrade's checkpoint has in it.
fn taken(arena: Allocator, bench: *Bench) ![]const u8 {
    const said = try ask(arena, bench, .take);
    try expectSays(said, "\"state\": \"taken\"");
    return bench.git(arena, &.{ "show", "--format=", "--name-only", "HEAD" });
}

/// Somebody plays the copy, to see the game on the new version, and it saves.
fn playByHand(arena: Allocator, bench: *Bench) !void {
    for ([_][]const u8{ "saves/auto.json", "saves/new.json", "snapshots/start.json" }) |path| try write(arena, try bench.copy(), path, "played by hand\n");
}

test "upgrade project: a game somebody plays in the copy saves there, and neither playing it again nor taking it takes that for the project's" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    try write(arena, bench.root, "saves/auto.json", "the person's\n");
    try bench.checkpoint();
    allocator.free(try bench.tryAndWait(.{}));

    try playByHand(arena, &bench);
    const again = try bench.tryAndWait(.{ .action = .again });
    defer allocator.free(again);
    // Both engines started from the same save, so there is no difference in it.
    for (bench.fake.calls.items) |call| try expectEqualStrings("the person's\n", call.save);
    try expect(std.mem.indexOf(u8, again, "saves/") == null);
    try playByHand(arena, &bench);
    try expectEqualStrings("project.json", try taken(arena, &bench));
    try expectEqualStrings("the person's\n", try read(arena, bench.root, "saves/auto.json"));
    try std.testing.expectError(error.FileNotFound, read(arena, bench.root, "saves/new.json"));
}

test "upgrade project: a save that a step of the upgrade writes anew is taken as the step wrote it, also when the copy was played since" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    try write(arena, bench.root, "saves/auto.json", "the person's\n");
    try bench.checkpoint();
    const migrations = [_]migrate.Migration{.{ .to = "1.2.0", .what = "a save is written anew", .run = struct {
        fn run(context: migrate.Context) migrate.Error!void {
            write(context.arena, context.root, "saves/auto.json", "the person's, as 1.2.0 writes it\n") catch return error.IoFailed;
        }
    }.run }};
    bench.session.upgrade_host.chain.migrations = &migrations;
    allocator.free(try bench.tryAndWait(.{}));
    try playByHand(arena, &bench);
    try expectEqualStrings("project.json\nsaves/auto.json", try taken(arena, &bench));
    try expectEqualStrings("the person's, as 1.2.0 writes it\n", try read(arena, bench.root, "saves/auto.json"));
}

test "upgrade project: a file marked as read-only on Windows stays so when an upgrade writes it, and when it is put back" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    try write(arena, bench.root, "scripts/kept.lua", "-- before\n");
    try write(arena, bench.root, "scripts/plain.lua", "-- before\n");
    try bench.checkpoint();
    const io = std.testing.io;
    const manifest = try std.fs.path.join(arena, &.{ bench.root, "project.json" });
    const kept = try std.fs.path.join(arena, &.{ bench.root, "scripts/kept.lua" });
    const plain = try std.fs.path.join(arena, &.{ bench.root, "scripts/plain.lua" });
    try take_mod.markReadOnly(io, manifest);
    try take_mod.markReadOnly(io, kept);
    allocator.free(try bench.tryAndWait(.{}));
    try write(arena, try bench.copy(), "scripts/kept.lua", "-- after\n");
    try write(arena, try bench.copy(), "scripts/plain.lua", "-- after\n");

    // Git takes the files and then not the checkpoint, a signature it cannot make: all is put back.
    _ = try bench.git(arena, &.{ "config", "commit.gpgSign", "true" });
    _ = try bench.git(arena, &.{ "config", "gpg.program", "no-such-program" });
    try expectSays(try ask(arena, &bench, .take), "no-such-program");
    try expectEqualStrings("-- before\n", try read(arena, bench.root, "scripts/kept.lua"));
    try expect(take_mod.isReadOnly(io, manifest) and take_mod.isReadOnly(io, kept));
    _ = try bench.git(arena, &.{ "config", "commit.gpgSign", "false" });

    try expectSays(try ask(arena, &bench, .take), "\"state\": \"taken\"");
    try expectEqualStrings("-- after\n", try read(arena, bench.root, "scripts/kept.lua"));
    try expect(take_mod.isReadOnly(io, manifest) and take_mod.isReadOnly(io, kept));
    try expect(!take_mod.isReadOnly(io, plain));
}

/// Whether the scene that is open has an entity of that name.
fn isOpen(bench: *Bench, name: []const u8) bool {
    for (0..16) |entity| if (std.mem.eql(u8, bench.session.world.getName(@intCast(entity)) orelse "", name)) return true;
    return false;
}

const by_hand =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 1, "name": "Hero", "components": { "Transform": { "position": [0, 0, 0] } } } ] }
    \\
;
const old_name =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 1, "name": "Hero", "components": { "Clasp": { "range": 2 } } } ] }
    \\
;

test "upgrade project: an open scene that nobody edited is no change of the project's, whoever wrote its file and with what names" {
    for ([_][]const u8{ by_hand, old_name }) |scene| {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var bench: Bench = .{};
        try bench.init(.{ .git = true });
        defer bench.deinit();
        try bench.session.registry.register(renamed_fixture.grip);
        bench.session.upgrade_host.chain.registry = &bench.session.registry;
        try write(arena, bench.root, "scenes/open.json", scene);
        try bench.checkpoint();
        try bench.session.ops().loadScene("scenes/open.json");
        allocator.free(try bench.tryAndWait(.{}));
        // A fix made in the copy, in the way whoever makes it writes a scene.
        const copy = try bench.copy();
        const fixed = try std.mem.replaceOwned(u8, arena, try read(arena, copy, "scenes/open.json"), "Hero", "Heroine");
        try write(arena, copy, "scenes/open.json", fixed);
        allocator.free(try bench.tryAndWait(.{ .action = .again }));
        try expectEqualStrings("project.json\nscenes/open.json", try taken(arena, &bench));
        try expectEqualStrings(fixed, try read(arena, bench.root, "scenes/open.json"));
        try expectEqualStrings("", try bench.git(arena, &.{ "status", "--porcelain" }));
        // And it is what is open now.
        try expect(isOpen(&bench, "Heroine"));
    }
}

test "upgrade project: an open scene with an edit that is not saved yet refuses an upgrade that changes it, with nothing written, and one that does not goes through" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    try write(arena, bench.root, "scenes/open.json", by_hand);
    try bench.checkpoint();
    try bench.session.ops().loadScene("scenes/open.json");
    allocator.free(try bench.tryAndWait(.{}));
    _ = try bench.session.ops().spawn(.{ .name = "Friend", .components_json = "{\"Transform\":{}}" });
    const copy = try bench.copy();
    try write(arena, copy, "scenes/open.json", try std.mem.replaceOwned(u8, arena, by_hand, "Hero", "Heroine"));
    const was = try common.filesOf(arena, &bench);
    const refused = try ask(arena, &bench, .take);
    try expectSays(refused, "\"state\": \"refused\"");
    try expectSays(refused, "open here with changes that are not saved yet: scenes/open.json");
    try common.expectAsItWas(arena, &bench, was);

    try write(arena, copy, "scenes/open.json", by_hand);
    try expectEqualStrings("project.json", try taken(arena, &bench));
    try expect(isOpen(&bench, "Friend"));
    try expectEqualStrings(by_hand, try read(arena, bench.root, "scenes/open.json"));
}

test "upgrade project: what programs write by themselves is not taken from the copy, and refuses nothing where the project has the same" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    try write(arena, bench.root, ".mcp.json", "{\"port\": 1}\n");
    try bench.checkpoint();
    allocator.free(try bench.tryAndWait(.{}));
    const copy = try bench.copy();
    // zigame's guides, written anew in both folders as each was opened.
    for ([_][]const u8{ "AGENTS.md", ".claude/CLAUDE.md" }) |path| {
        try write(arena, copy, path, "the guide of 1.2.0\n");
        try write(arena, bench.root, path, "the guide of 1.2.0\n");
    }
    // Where the copy's own zigame answered, and that somebody looked at it.
    try write(arena, copy, ".mcp.json", "{\"port\": 2}\n");
    try write(arena, copy, ".DS_Store", "looked at\n");
    try write(arena, copy, "scenes/.DS_Store", "looked at\n");
    try write(arena, bench.root, "scenes/.DS_Store", "looked at too\n");
    try write(arena, copy, "fixed.txt", "the jump is higher\n");
    try expectEqualStrings("fixed.txt\nproject.json", try taken(arena, &bench));
    try expectEqualStrings("{\"port\": 1}\n", try read(arena, bench.root, ".mcp.json"));
    try std.testing.expectError(error.FileNotFound, read(arena, bench.root, ".DS_Store"));
    try expectEqualStrings("looked at too\n", try read(arena, bench.root, "scenes/.DS_Store"));
}

test "upgrade project: a .env that somebody made or changed in the copy would be gone with it, so nothing is taken until it is moved out" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    try bench.checkpoint();
    // Git has not been told that a `.env` stays out, as an older zigame left it.
    try write(arena, bench.root, ".git/info/exclude", "");
    try write(arena, bench.root, ".env", "KEY=the person's\n");
    allocator.free(try bench.tryAndWait(.{}));
    const copy = try bench.copy();
    try write(arena, copy, ".env", "KEY=changed in the copy\n");
    try write(arena, copy, "server/.env.local", "KEY=made in the copy\n");
    try write(arena, copy, "server/.env.sample", "KEY=\n");
    for ([_][]const u8{ ".env", "server/.env.local" }) |path| {
        const said = try ask(arena, &bench, .take);
        try expectSays(said, "\"state\": \"refused\"");
        try expectSays(said, try std.fmt.allocPrint(arena, "move {s} out of ", .{path}));
        try std.Io.Dir.cwd().deleteFile(std.testing.io, try std.fs.path.join(arena, &.{ copy, path }));
    }
    try expectEqualStrings("project.json\nserver/.env.sample", try taken(arena, &bench));
    try expectEqualStrings("KEY=the person's\n", try read(arena, bench.root, ".env"));
}
