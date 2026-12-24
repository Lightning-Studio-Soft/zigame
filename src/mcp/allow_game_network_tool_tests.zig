//! **A game's network request in the agent's run asks the person**
//! (docs/NETWORKING.md → "When the agent's run asks", docs/PRIVACY.md → "What
//! reaches the network"). A game's own
//! `join_game` / `host_game` row or `zigame.net.join` / `host` in a run the
//! agent started (its `play` or `step` through the MCP server) opens nothing
//! and names the request; `allow_game_network`, which asks the person (the
//! editor's approval card, a terminal CLI's own prompt), opens exactly that
//! request, once. A play test, a replay and an untrusted project never ask.
//! Every call here is the agent's real road: `tools.call` on a thread of its
//! own through the mailbox, a person thread pumping. Loopback only.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const gameflow_ops = @import("../ops/gameflow_ops.zig");
const udp = @import("../net/udp.zig");
const Patience = @import("../harness/patience.zig").Patience;
const agent_api = @import("../agent/api.zig");
const codex = @import("../agent/codex.zig");
const gemini = @import("../agent/gemini.zig");
const antigravity = @import("../agent/antigravity.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// A trusted project whose one entity's script joins `address` as it starts.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(address: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "netgame" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "netgame", .{ .git = false });
        project.deinit();
        const script = try std.fmt.allocPrint(allocator,
            \\function on_start(self)
            \\  zigame.net.join("{s}")
            \\end
        , .{address});
        defer allocator.free(script);
        try writeFile(root, "scripts/net_join.lua", script);
        try writeFile(root, "scenes/joiner.json",
            \\{"zigame_scene":1,"entities":[{"id":1,"name":"Joiner","parent":null,"components":{"Transform":{},"Script":{"path":"scripts/net_join.lua"}}}]}
        );
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.ops().loadScene("scenes/joiner.json");
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

fn writeFile(root: []const u8, relative: []const u8, contents: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ root, relative });
    defer allocator.free(path);
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(std.testing.io, parent);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = contents });
}

const Called = struct { text: []const u8, is_error: bool };

/// **The agent's CLI, played**: one `tools/call` on a thread of its own
/// through the mailbox (`threadSafeOps`, which the owner runs as
/// `agentOps`), the owner thread pumping until it answers.
fn agentCall(session: *Session, arena: std.mem.Allocator, name: []const u8, arguments_json: []const u8) !Called {
    const Runner = struct {
        session: *Session,
        arena: std.mem.Allocator,
        name: []const u8,
        arguments: std.json.ObjectMap,
        document: std.Io.Writer.Allocating,
        problem: []const u8 = "",
        failure: ?anyerror = null,
        done: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            var out: std.json.Stringify = .{ .writer = &self.document.writer };
            tools.call(.{ .arena = self.arena, .io = std.testing.io, .ops = self.session.threadSafeOps() }, self.name, self.arguments, &out, &self.problem) catch |err| {
                self.failure = err;
            };
        }
    };
    const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
    var runner: Runner = .{ .session = session, .arena = arena, .name = name, .arguments = arguments.object, .document = .init(arena) };
    const thread = try std.Thread.spawn(.{}, Runner.run, .{&runner});
    while (!runner.done.load(.acquire)) {
        _ = session.pump();
        std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    thread.join();
    if (runner.failure) |err| {
        std.debug.print("{s}: {s} {s}\n", .{ name, @errorName(err), runner.problem });
        return err;
    }
    const reply = try std.json.parseFromSliceLeaky(std.json.Value, arena, runner.document.written(), .{});
    const is_error = if (reply.object.get("isError")) |flag| flag.bool else false;
    return .{ .text = reply.object.get("content").?.array.items[0].object.get("text").?.string, .is_error = is_error };
}

fn has(text: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, text, needle) != null;
}

/// The game's network requests as the agent reads them: the `events` trace's
/// `net_request` rows (the log says the same in words; a test binary keeps no
/// log ring).
fn traced(session: *Session, arena: std.mem.Allocator) ![]const u8 {
    return (try agentCall(session, arena, "events", "{\"kind\":\"net_request\"}")).text;
}

test "agent_net_ask: in the agent's run a game's join opens nothing and tells the agent how to ask the person" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture = try Fixture.init("127.0.0.1:9");
    defer fixture.deinit();
    const session = fixture.session;

    _ = try agentCall(session, arena, "play", "{}");
    _ = try agentCall(session, arena, "step", "{\"frames\":2}");
    try expect(session.net_live == null);
    // The agent reads what the game asked and the call that asks the person.
    const rows = try traced(session, arena);
    if (!has(rows, "allow_game_network")) std.debug.print("net_request rows: {s}\n", .{rows});
    try expect(has(rows, "join 127.0.0.1:9"));
    try expect(has(rows, "asks the person"));
    try expect(has(rows, "allow_game_network"));
}

test "agent_net_allow_once: the person's yes opens exactly the join the game asked for, once, over loopback" {
    if (!udp.available) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The other player: the person's own `zigame net host` on this machine.
    var host_fixture = try Fixture.init("127.0.0.1:9");
    defer host_fixture.deinit();
    const host = host_fixture.session;
    try host.ops().setPlayState(.playing);
    host.netHost(0, .{ .model = .state_sync, .expected_players = 2 }) catch |err| switch (err) {
        error.IoFailed, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
    const host_status = try host.ops().netStatus(allocator);
    defer Session.freeNetStatus(allocator, host_status);
    const port = host_status.address[(std.mem.lastIndexOfScalar(u8, host_status.address, ':') orelse return error.NoPort) + 1 ..];
    const address = try std.fmt.allocPrint(arena, "127.0.0.1:{s}", .{port});

    var fixture = try Fixture.init(address);
    defer fixture.deinit();
    const session = fixture.session;
    _ = try agentCall(session, arena, "play", "{}");
    _ = try agentCall(session, arena, "step", "{\"frames\":2}");
    try expect(session.net_live == null);

    // A request the game did not make is refused, naming the one it did.
    const other = try agentCall(session, arena, "allow_game_network", "{\"request\":\"join 10.0.0.1:4242\"}");
    try expect(other.is_error);
    try expect(has(other.text, try std.fmt.allocPrint(arena, "join {s}", .{address})));
    try expect(session.net_live == null);

    // The person said yes (the card's Allow once, or the CLI's own prompt):
    // exactly that join opens, with the game's own options.
    const wanted = try std.fmt.allocPrint(arena, "{{\"request\":\"join {s}\"}}", .{address});
    const allowed = try agentCall(session, arena, "allow_game_network", wanted);
    if (allowed.is_error) std.debug.print("allow_game_network: {s}\n", .{allowed.text});
    try expect(!allowed.is_error);
    try expect(has(allowed.text, address));
    try expect(session.net_live != null);
    // A real join on this machine: the host counts two players. No deadline:
    // the join crosses a socket, and a busy machine delivers it late.
    var patience: Patience = .start(std.testing.io, "the host to count the joined player");
    while (host.net_live.?.net.playerCount() < 2) {
        _ = patience.due();
        _ = host.advance(1.0 / 60.0);
        _ = session.advance(1.0 / 60.0);
        std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 2), @as(usize, host.net_live.?.net.playerCount()));

    // Allow once is one request: nothing is waiting any more.
    const again = try agentCall(session, arena, "allow_game_network", wanted);
    try expect(again.is_error);
    try expect(has(again.text, "not waiting"));
}

test "agent_net_person_play: the person's own Play of a trusted project still joins without asking" {
    if (!udp.available) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture = try Fixture.init("127.0.0.1:9");
    defer fixture.deinit();
    const session = fixture.session;
    // The editor's preview: a person's window, Play pressed by the person.
    session.interactive_play = true;
    try session.ops().setPlayState(.playing);
    _ = session.advance(1.0 / 60.0);
    try expect(session.net_live != null);
    const rows = try traced(session, arena);
    try expect(has(rows, "opened"));
    try expect(!has(rows, "asks the person"));
}

test "agent_net_deny: a request nobody allows stays closed, and Stop withdraws it" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture = try Fixture.init("127.0.0.1:9");
    defer fixture.deinit();
    const session = fixture.session;
    // The agent plays in the editor's preview: still the agent's run.
    session.interactive_play = true;
    _ = try agentCall(session, arena, "play", "{}");
    _ = try agentCall(session, arena, "step", "{\"frames\":2}");
    try expect(has(try traced(session, arena), "asks the person"));
    // The person denied (the tool never ran): the game plays on, closed.
    _ = try agentCall(session, arena, "step", "{\"frames\":30}");
    try expect(session.net_live == null);
    // Stop ends the run, and with it the question: an answer that comes
    // after opens nothing.
    _ = try agentCall(session, arena, "stop", "{}");
    const late = try agentCall(session, arena, "allow_game_network", "{\"request\":\"join 127.0.0.1:9\"}");
    try expect(late.is_error);
    try expect(has(late.text, "not waiting"));
    try expect(session.net_live == null);
}

test "agent_net_never: a play test and a replay's scratch run never open the network, and never ask" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture = try Fixture.init("127.0.0.1:9");
    defer fixture.deinit();
    const session = fixture.session;
    try writeFile(fixture.root, "tests/net.lua",
        \\test("the joiner starts", function(t)
        \\  t.load("scenes/joiner.json")
        \\  t.step(3)
        \\  local rows = t.events{ kind = "net_request" }
        \\  t.expect(#rows >= 1, "the join was traced")
        \\  for _, row in ipairs(rows) do
        \\    t.expect(string.find(row.detail, "play_test", 1, true) ~= nil, "refused as a play test: " .. row.detail)
        \\    t.expect(string.find(row.detail, "asks the person", 1, true) == nil, "never asks: " .. row.detail)
        \\  end
        \\end)
    );
    // The agent's `run_tests`: a play test borrows the session, and its
    // case reads the trace itself (the Stop after a case empties it).
    const tests_ran = try agentCall(session, arena, "run_tests", "{\"filter\":\"net\"}");
    if (!has(tests_ran.text, "\"failed\":0")) std.debug.print("run_tests: {s}\n", .{tests_ran.text});
    try expect(has(tests_ran.text, "\"passed\":1"));
    try expect(has(tests_ran.text, "\"failed\":0"));
    try expect(session.net_live == null);
    try expect(session.net_ask == null);

    // A replay plays from a scratch copy the same way (`harness_ops.replay`
    // opens its runner with `beginScratch`): in the agent's run it is
    // refused outright, never asked.
    _ = try agentCall(session, arena, "play", "{}");
    const kept = gameflow_ops.beginScratch(session);
    _ = try agentCall(session, arena, "step", "{\"frames\":2}");
    gameflow_ops.endScratch(session, kept);
    try expect(session.net_live == null);
    try expect(!has(try traced(session, arena), "asks the person"));
    const refused = try agentCall(session, arena, "allow_game_network", "{\"request\":\"join 127.0.0.1:9\"}");
    try expect(refused.is_error);
    try expect(has(refused.text, "not waiting"));
}

test "agent_net_untrusted: an untrusted project's game never even asks" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture = try Fixture.init("127.0.0.1:9");
    defer fixture.deinit();
    const session = fixture.session;
    session.trusted = false;
    _ = try agentCall(session, arena, "play", "{}");
    _ = try agentCall(session, arena, "step", "{\"frames\":2}");
    try expect(session.net_live == null);
    const rows = try traced(session, arena);
    try expect(has(rows, "untrusted"));
    try expect(!has(rows, "asks the person"));
    const asked = try agentCall(session, arena, "allow_game_network", "{\"request\":\"join 127.0.0.1:9\"}");
    try expect(asked.is_error);
    try expect(has(asked.text, "not trusted"));
    try expect(session.net_live == null);
}

test "agent_net_prompt: allow_game_network always asks — the CLI's prompt mark, on no provider's allowlist" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    try tools.writeToolList(&out);
    const listed = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
    var seen = false;
    for (listed.array.items) |entry| {
        if (!std.mem.eql(u8, entry.object.get("name").?.string, "allow_game_network")) continue;
        const meta = entry.object.get("_meta") orelse return error.NoInteractionMeta;
        try expect(meta.object.get("anthropic/requiresUserInteraction").?.bool);
        seen = true;
    }
    try expect(seen);
    for (std.enums.values(agent_api.Provider)) |provider| {
        const allowed: []const []const u8 = switch (provider) {
            .claude => &agent_api.default_allowed_tools,
            .codex => &codex.default_allowed_tools,
            .gemini => &gemini.default_allowed_tools,
            .antigravity => &antigravity.default_allowed_tools,
        };
        for (allowed) |name| try expect(std.mem.indexOf(u8, name, "allow_game_network") == null);
    }
}
