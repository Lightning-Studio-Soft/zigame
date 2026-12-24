//! **The arena** (`src/net/arena/`, docs/NETWORKING.md → "The arena"): a small
//! game with everything a player does in a networked one: doors with levers,
//! coins, barrels and crates, a gun, a blast and a heal. Four bots on four
//! machines play it at 150 ms ± 20 each way with one packet in twenty lost, one
//! simulated minute (ten under `ZIGAME_NET_LONG=1`). It is an example to copy as
//! well: nothing in it is there for the test.
//!
//! What is held:
//! - **no action is counted twice or lost.** Each one a client starts is decided
//!   by the host once and answered once, with the same answer; and the game's own
//!   numbers are what happened in the host's world: a shot for every bullet that
//!   was born there, a coin for every one that is gone;
//! - a blast's and a heal's flash is on the player it is about, on every screen;
//! - with the keys let go, every client shows the host's world;
//! - the host's frames, actions and view lags replay its digest at every tick;
//! - `zigame check` has nothing to say of the project.
const std = @import("std");
const actions = @import("actions.zig");
const action_ops = @import("../ops/action_ops.zig");
const components = @import("../components/mod.zig");
const component_registry = @import("../ecs/component_registry.zig");
const input_frame_mod = @import("input_frame.zig");
const project_mod = @import("../project/project.zig");
const sim_harness = @import("sim_harness.zig");
const state_sync_client = @import("state_sync_client.zig");
const validate = @import("../project/validate.zig");
const Driver = @import("driver.zig").Driver;
const Session = @import("../ops/ops.zig").Session;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const files = [_][2][]const u8{
    .{ "scenes/main.json", @embedFile("arena/scenes/main.json") },
    .{ "scripts/player.lua", @embedFile("arena/scripts/player.lua") },
    .{ "scripts/game.lua", @embedFile("arena/scripts/game.lua") },
    .{ "prefabs/bullet.json", @embedFile("arena/prefabs/bullet.json") },
    .{ "prefabs/coin.json", @embedFile("arena/prefabs/coin.json") },
    .{ "prefabs/barrel.json", @embedFile("arena/prefabs/barrel.json") },
    .{ "prefabs/burst.json", @embedFile("arena/prefabs/burst.json") },
    .{ "cues/blast.cue.json", @embedFile("arena/cues/blast.cue.json") },
    .{ "cues/boom.cue.json", @embedFile("arena/cues/boom.cue.json") },
    .{ "cues/flash.cue.json", @embedFile("arena/cues/flash.cue.json") },
    .{ "cues/glow.cue.json", @embedFile("arena/cues/glow.cue.json") },
    .{ "cues/spark.cue.json", @embedFile("arena/cues/spark.cue.json") },
    .{ "cues/sparkle.cue.json", @embedFile("arena/cues/sparkle.cue.json") },
};

/// The arena in a temp directory.
const Arena = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn create() !Arena {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = try std.fs.path.join(allocator, &.{ buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)], "arena" });
        errdefer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, "empty", "Arena", .{ .git = false });
        defer project.deinit();
        for (files) |file| try project.writeFile(file[0], file[1]);
        const manifest = try std.json.parseFromSlice(std.json.Value, allocator, @embedFile("arena/project.json"), .{});
        defer manifest.deinit();
        for ([_][]const u8{ "input", "collision", "net" }) |key| {
            const text = try std.json.Stringify.valueAlloc(allocator, manifest.value.object.get(key).?, .{});
            defer allocator.free(text);
            try project.setManifestKey(allocator, key, text);
        }
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *Arena) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// Ten simulated minutes, and the one of every run.
const full_ticks: u64 = 36_000;
const short_ticks: u64 = 3_600;
/// With the keys let go: the coins lie again, the mana is full.
const rest_ticks: u64 = 900;

const players = 4;
/// Everything a player does here that goes by an action.
const kinds = [_][]const u8{ "@shoot", "@use", "@collect", "blast", "heal" };
const numbers = [_][]const u8{ "coins", "pulls", "shots1", "shots2", "shots3", "shots4", "blasts", "heals", "falls", "mana1", "mana2", "mana3", "mana4" };

/// One action, as its player's machine and the host's each logged it.
const Entry = struct {
    name: actions.Name,
    started: u32 = 0,
    confirmed: u32 = 0,
    taken_back: u32 = 0,
    done: u32 = 0,
    refused: u32 = 0,

    /// Decided once, and the same on both.
    fn isRight(self: *const Entry) bool {
        return self.started == 1 and self.done + self.refused == 1 and self.confirmed == self.done and self.taken_back == self.refused;
    }
};

/// What the four machines did, written down as they did it.
const Book = struct {
    const Key = struct { slot: u8, number: u32 };
    const Born = std.AutoArrayHashMapUnmanaged(u64, void);

    play_ticks: u64,
    /// The clients' actions.
    entries: std.AutoArrayHashMapUnmanaged(Key, Entry) = .empty,
    /// What the host's own player did, of each kind.
    own: [kinds.len]u32 = @splat(0),
    /// Lines of each log read, and how many were gone before they were.
    read: [players + 1]u64 = @splat(0),
    unread: u64 = 0,
    /// Everything of its kind that ever stood in the host's world, by birth;
    /// the bullets in the clients' too.
    coins: Born = .empty,
    bullets: [players + 1]Born = @splat(.empty),
    most_bullets: [players + 1]usize = @splat(0),
    /// Cues of each machine read, the flashes of the two skills among them, and
    /// those with no player there.
    cues_read: [players + 1]u64 = @splat(0),
    flashes: u32 = 0,
    astray: u32 = 0,
    /// The levers, and how often one was pulled.
    levers: [2]bool = @splat(false),
    pulled: u32 = 0,
    sessions: [players + 1]?*Session = @splat(null),
    drivers: [players + 1]?*Driver = @splat(null),
    /// The host's numbers at the end, and the coins that lie there then.
    final: [numbers.len]f64 = @splat(0),
    coins_left: usize = 0,
    /// How the clients' worlds differ from the host's at the end.
    differences: std.Io.Writer.Allocating = .init(allocator),
    failed: bool = false,

    fn deinit(self: *Book) void {
        self.entries.deinit(allocator);
        self.coins.deinit(allocator);
        for (&self.bullets) |*born| born.deinit(allocator);
        self.differences.deinit();
    }

    /// The bots' own walk while the match is on, then nothing.
    fn drive(ctx: *anyopaque, _: u8, tick: u64, _: *Session) ?input_frame_mod.InputFrame {
        const self: *Book = @ptrCast(@alignCast(ctx));
        return if (tick < self.play_ticks) null else .{};
    }

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, driver: *Driver) void {
        const self: *Book = @ptrCast(@alignCast(ctx));
        self.look(slot, tick, session, driver) catch {
            self.failed = true;
        };
    }

    fn look(self: *Book, slot: u8, tick: u64, session: *Session, driver: *Driver) !void {
        self.sessions[slot] = session;
        self.drivers[slot] = driver;
        const log = &session.actions;
        if (log.logged - self.read[slot] > action_ops.log_len) self.unread += log.logged - self.read[slot] - action_ops.log_len;
        while (self.read[slot] < log.logged) : (self.read[slot] += 1) {
            if (log.logged - self.read[slot] > action_ops.log_len) continue;
            const line = &log.recent[@intCast(self.read[slot] % action_ops.log_len)];
            if (line.slot == 1) {
                for (kinds, &self.own) |kind, *times| times.* += @intFromBool(line.outcome == .done and std.mem.eql(u8, line.name.slice(), kind));
                continue;
            }
            const place = try self.entries.getOrPut(allocator, .{ .slot = line.slot, .number = line.number });
            if (!place.found_existing) place.value_ptr.* = .{ .name = line.name };
            const entry = place.value_ptr;
            switch (line.outcome) {
                .predicted => entry.started += 1,
                .confirmed => entry.confirmed += 1,
                .taken_back => entry.taken_back += 1,
                .done => entry.done += 1,
                // On a client: turned down before anybody else heard of it.
                .refused => if (slot == 1) {
                    entry.refused += 1;
                } else {
                    _ = self.entries.swapRemove(.{ .slot = line.slot, .number = line.number });
                },
            }
        }
        const world = &session.world;
        const cues = &session.cues;
        while (self.cues_read[slot] < cues.played) : (self.cues_read[slot] += 1) {
            const cue = cues.last(cues.played - 1 - self.cues_read[slot]) orelse continue;
            if (!std.mem.eql(u8, cue.name.slice(), "blast") and !std.mem.eql(u8, cue.name.slice(), "glow")) continue;
            self.flashes += 1;
            self.astray += @intFromBool(!isByPlayer(session, .{ cue.at[0], cue.at[1], cue.at[2] }));
        }
        for (world.entitiesWith(components.Projectile)) |bullet| try self.bullets[slot].put(allocator, world.entity_table.birth(bullet), {});
        self.most_bullets[slot] = @max(self.most_bullets[slot], world.entitiesWith(components.Projectile).len);
        if (slot == 1) {
            for (world.entitiesWith(components.Collectible)) |coin| try self.coins.put(allocator, world.entity_table.birth(coin), {});
            for ([_][]const u8{ "North Lever", "South Lever" }, &self.levers) |name, *was| {
                const state = world.getComponent(session.findEntityByName(name).?, components.Switch).?.state;
                self.pulled += @intFromBool(state != was.*);
                was.* = state;
            }
        }
        if (tick == self.play_ticks + rest_ticks and slot == players) try self.compare();
    }

    /// Whether a player stands at `at` on this machine, give or take a step.
    fn isByPlayer(session: *const Session, at: [3]f32) bool {
        for (session.world.entitiesWith(components.PlayerSlot)) |player| {
            const there = session.world.getComponent(player, components.Transform).?.position;
            if (state_sync_client.distance(at, .{ there[0], there[1], there[2] }) < 0.5) return true;
        }
        return false;
    }

    /// Every client's world against the host's, now that nothing moves.
    fn compare(self: *Book) !void {
        const host = self.sessions[1].?;
        for (numbers, &self.final) |name, *value| value.* = numberOf(host, name);
        self.coins_left = host.world.entitiesWith(components.Collectible).len;
        for (2..players + 1) |slot| {
            const session = self.sessions[slot].?;
            const client = self.drivers[slot].?.syncClient().?;
            for (host.world.entitiesWith(components.Replicated)) |entity| {
                const name = host.world.getName(entity) orelse "?";
                const remote = client.remotes.getPtr(entity) orelse {
                    try self.differences.writer.print("client {d}: no {s}\n", .{ slot, name });
                    continue;
                };
                if (host.world.getComponent(entity, components.Transform)) |there| {
                    const here = session.world.getComponent(remote.local, components.Transform).?;
                    const apart = state_sync_client.distance(.{ there.position[0], there.position[1], there.position[2] }, .{ here.position[0], here.position[1], here.position[2] });
                    if (apart > 0.01) try self.differences.writer.print("client {d}: {s} is {d:.3} m from the host's\n", .{ slot, name, apart });
                }
                if (host.world.getComponent(entity, components.Health)) |there| {
                    const here = session.world.getComponent(remote.local, components.Health).?;
                    if (here.current != there.current) try self.differences.writer.print("client {d}: {s} has {d} health, the host's {d}\n", .{ slot, name, here.current, there.current });
                }
            }
            const extra = session.world.entitiesWith(components.Replicated).len;
            const all = host.world.entitiesWith(components.Replicated).len;
            if (extra != all) try self.differences.writer.print("client {d}: {d} sent things, the host {d}\n", .{ slot, extra, all });
            for (numbers) |name| {
                const here = numberOf(session, name);
                if (here != numberOf(host, name)) try self.differences.writer.print("client {d}: {s} is {d}, the host's {d}\n", .{ slot, name, here, numberOf(host, name) });
            }
        }
    }

    const Count = struct { started: u32 = 0, done: u32 = 0, refused: u32 = 0 };

    /// Of one kind, one client's or all three's (0): how many were started, and
    /// what the host did with them.
    fn count(self: *const Book, kind: []const u8, slot: u8) Count {
        var of: Count = .{};
        for (self.entries.keys(), self.entries.values()) |key, *entry| {
            if (!std.mem.eql(u8, entry.name.slice(), kind) or (slot != 0 and key.slot != slot)) continue;
            of.started += entry.started;
            of.done += entry.done;
            of.refused += entry.refused;
        }
        return of;
    }

    /// Of one kind, everything done: the clients' and the host's own.
    fn done(self: *const Book, kind: []const u8) usize {
        for (kinds, self.own) |one, own| {
            if (std.mem.eql(u8, one, kind)) return self.count(kind, 0).done + own;
        }
        unreachable;
    }

    /// One of the game's numbers as the host had it at the end.
    fn number(self: *const Book, name: []const u8) usize {
        for (numbers, self.final) |one, value| {
            if (std.mem.eql(u8, one, name)) return @trunc(value);
        }
        unreachable;
    }
};

fn numberOf(session: *Session, name: []const u8) f64 {
    return components.variables_mod.getNumber(&session.world, name) orelse -1;
}

fn playTicks() u64 {
    const text = std.testing.environ.getAlloc(allocator, "ZIGAME_NET_LONG") catch return short_ticks;
    defer allocator.free(text);
    return if (std.mem.eql(u8, std.mem.trim(u8, text, " \r\n"), "1")) full_ticks else short_ticks;
}

test "the arena: four bots at 150 ms, 5 % loss: no action twice or lost, and every screen ends as the host's" {
    var arena = try Arena.create();
    defer arena.deinit();
    var book = Book{ .play_ticks = playTicks() };
    defer book.deinit();
    var report = try sim_harness.run(allocator, std.testing.io, arena.root, .{
        .model = .state_sync,
        .peers = players,
        .ticks = book.play_ticks + rest_ticks,
        .conditions = .{ .latency_ms = 150, .jitter_ms = 20, .loss_percent = 5 },
        .input_rate = 0.2,
        .seed = 7,
        .verify_replay = true,
        .drive = .{ .ctx = &book, .call = Book.drive },
        .watch = .{ .ctx = &book, .call = Book.watch },
    });
    defer report.deinit(allocator);
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    const out = &text.writer;
    try report.writeText(out);
    try expect(!book.failed);
    var wrong: usize = 0;
    for (book.entries.keys(), book.entries.values()) |key, *entry| {
        if (entry.isRight()) continue;
        wrong += 1;
        if (wrong <= 5) try out.print("  wrong: player {d}'s {s} {d}: started {d}, done {d}, refused {d}, confirmed {d}, taken back {d}\n", .{ key.slot, entry.name.slice(), key.number, entry.started, entry.done, entry.refused, entry.confirmed, entry.taken_back });
    }
    for (kinds) |kind| {
        const of = book.count(kind, 0);
        try out.print("  {s}: the clients started {d}, the host did {d} and refused {d}\n", .{ kind, of.started, of.done, of.refused });
    }
    try out.print("  {d} of {d} actions wrong; bullets born {any}, at once {any}; levers pulled {d} times\n{s}", .{ wrong, book.entries.count(), [_]usize{ book.bullets[1].count(), book.bullets[2].count(), book.bullets[3].count(), book.bullets[4].count() }, book.most_bullets[1..].*, book.pulled, book.differences.written() });
    try out.print("  the skills' flashes on the four screens: {d}, of them with no player there {d}\n", .{ book.flashes, book.astray });
    for (numbers, book.final) |name, value| try out.print("  {s} {d}", .{ name, value });
    try out.print("; coins that ever lay there {d}, at the end {d}\n", .{ book.coins.count(), book.coins_left });
    std.debug.print("{s}", .{text.written()});

    try expect(report.in_sync);
    try expectEqual(@as(?u64, null), report.replay_first_mismatch);
    try expectEqual(book.play_ticks + rest_ticks, report.replay_ticks_compared);
    for (report.peers[1..]) |client| {
        try expectEqual(@as(u64, 0), client.entries_mismatched);
        try expectEqual(@as(u64, 0), client.actions_open);
    }
    try expectEqual(@as(u64, 0), book.unread);
    try expectEqual(@as(usize, 0), wrong);
    try std.testing.expectEqualStrings("", book.differences.written());
    // What the game counted is what was done: each once.
    for ([_][]const u8{ "shots2", "shots3", "shots4" }, 2..) |name, slot| try expectEqual(book.count("@shoot", @intCast(slot)).done, book.number(name));
    try expectEqual(book.done("blast"), book.number("blasts"));
    try expectEqual(book.done("heal"), book.number("heals"));
    try expectEqual(book.coins.count() - book.coins_left, book.number("coins"));
    try expectEqual(book.pulled, book.number("pulls"));
    try expectEqual(@as(u32, 0), book.astray);
    // And there was a game.
    const minutes = book.play_ticks / short_ticks;
    try expect(book.flashes >= 80 * minutes);
    for (kinds, [_]u64{ 100, 2, 5, 20, 2 }) |kind, least| try expect(book.count(kind, 0).done >= least * minutes);
    try expect(book.number("falls") >= minutes);
}

test "zigame check has nothing to say of the arena" {
    var arena = try Arena.create();
    defer arena.deinit();
    var project = try project_mod.Project.open(allocator, arena.root);
    defer project.deinit();
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const found = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, found);
    for (found) |one| std.debug.print("arena: {t} {s}: {s}\n", .{ one.severity, one.path orelse "", one.message });
    try expectEqual(@as(usize, 0), found.len);
}
