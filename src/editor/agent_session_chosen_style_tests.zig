//! **A style the person chose is applied without a card**:
//! once the person picked a
//! look on the question card, the agent's `set_art_style` naming that look
//! runs with no approval card, whichever CLI asks through the one
//! approve bridge — and the chat is told which (`takeChosenStyles`). A style
//! the person did not pick still asks, another tool after a question asks as
//! before, a read-only turn still refuses, and nothing is written to the
//! "Always allow" store: a new session asks again.
const std = @import("std");
const agent_session = @import("agent_session.zig");
const agent = @import("../agent/agent.zig");
const ask_ops = @import("../ops/ask_ops.zig");
const permissions = @import("../project/permissions.zig");
const Project = @import("../project/project.zig").Project;
const Patience = @import("../harness/patience.zig").Patience;

const AgentSession = agent_session.AgentSession;
const api = agent.api;
const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

/// The journey's own question card: a scope and a look.
const card_input =
    \\{"questions":[{"question":"How long should the game be?","header":"Scope","options":[{"label":"Three short levels","description":"About five minutes"},{"label":"One level","description":"Two minutes"}],"multiSelect":false},{"question":"Which look?","header":"Art style","options":[{"label":"Low-poly","description":"Flat facets"},{"label":"Toon, with outlines","description":"Bands and ink"},{"label":"Pixel art","description":"Chunky"}],"multiSelect":false}]}
;

/// The card's Submit, as `chat_fold.questionAnswersJson` writes it: one
/// option per question.
fn picked(comptime look: []const u8) []const u8 {
    return "{\"questions\":[],\"answers\":{\"How long should the game be?\":\"One level\",\"Which look?\":\"" ++ look ++ "\"}}";
}

const set_art_style = "mcp__zigame__set_art_style";

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    store_file: []u8,
    project: Project,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        const store_file = try std.fs.path.join(allocator, &.{ buffer[0..length], "config", "permissions.json" });
        errdefer allocator.free(store_file);
        const project = try Project.createWithOptions(allocator, root, "empty", "Game", .{ .git = false });
        return .{ .tmp = tmp, .root = root, .store_file = store_file, .project = project };
    }

    fn deinit(self: *Fixture) void {
        self.project.deinit();
        allocator.free(self.store_file);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// A session over the project with `provider` "installed" (nothing is
    /// spawned: the bridge works without the CLI) and the store in the
    /// sandbox.
    fn session(self: *Fixture, provider: api.Provider) !*AgentSession {
        const live = try AgentSession.createWith(allocator, &self.project, .{}, .{
            .provider = provider,
            .executable = try allocator.dupe(u8, "C:/fake/zigame-chosen-style-test.exe"),
            .version = null,
            .install_hint = agent.discover.installHint(provider),
        });
        errdefer live.destroy();
        try live.setPermissionsFile(self.store_file);
        // Google's host takes a question only from a CLI that runs.
        if (provider == .antigravity) live.host.antigravity.refusing = false;
        return live;
    }

    /// Whether the store allows `tool` in this project.
    fn storeAllows(self: *Fixture, tool: []const u8) bool {
        return permissions.allowsIn(allocator, io, self.store_file, self.project.root, .of(tool));
    }
};

/// One bridge call on its own thread, the way the MCP server's connection
/// task makes it while the CLI waits.
const BridgeCall = struct {
    live: *AgentSession,
    tool_name: []const u8,
    input_json: []const u8,
    reply: ?[]u8 = null,
    thread: ?std.Thread = null,
    /// Set once the call returned (read on the test's thread).
    done: std.atomic.Value(bool) = .init(false),

    fn start(self: *BridgeCall) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *BridgeCall) void {
        const handler = self.live.approveHandler();
        self.reply = handler.call(handler.ctx, allocator, .{ .tool_name = self.tool_name, .input_json = self.input_json, .tool_use_id = "toolu_style" }) catch null;
        self.done.store(true, .release);
    }

    /// The reply (the caller frees), after the call returned.
    fn finish(self: *BridgeCall) ![]u8 {
        if (self.thread) |thread| thread.join();
        self.thread = null;
        const reply = self.reply orelse return error.NoReply;
        self.reply = null;
        return reply;
    }

    /// A failed test: end the wait the way a stopped session does.
    fn deinit(self: *BridgeCall) void {
        if (self.thread) |thread| {
            self.live.stop();
            thread.join();
        }
        if (self.reply) |reply| allocator.free(reply);
    }
};

/// The next card the session queues — a question's or a permission's — polled
/// with no deadline; null when `call` returned without one.
const Card = union(enum) { question: []u8, permission: []u8 };

fn nextCard(live: *AgentSession, call: *const BridgeCall) !?Card {
    var patience: Patience = .start(io, "the bridge's card");
    while (true) {
        const events = try live.poll(allocator);
        defer live.freeEvents(allocator, events);
        for (events) |event| switch (event) {
            .question => |question| return .{ .question = try allocator.dupe(u8, question.id) },
            .permission_request => |request| return .{ .permission = try allocator.dupe(u8, request.id) },
            else => {},
        };
        // Answered without a card: none is coming.
        if (call.done.load(.acquire)) return null;
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
}

/// The agent asks the journey's question (`tool_name`: Claude's own
/// `AskUserQuestion` and `ask_person` both arrive as `ask_ops.card_tool_name`)
/// and the person submits `answers_json` on the question card.
fn askTheQuestion(live: *AgentSession, answers_json: []const u8) !void {
    var call: BridgeCall = .{ .live = live, .tool_name = ask_ops.card_tool_name, .input_json = card_input };
    try call.start();
    defer call.deinit();
    const card = (try nextCard(live, &call)) orelse return error.NoQuestionCard;
    switch (card) {
        .question => |id| {
            defer allocator.free(id);
            try live.answerQuestion(id, answers_json);
        },
        .permission => |id| {
            allocator.free(id);
            return error.ApprovalCardInsteadOfQuestion;
        },
    }
    const reply = try call.finish();
    defer allocator.free(reply);
    try expect(isAllow(reply));
}

/// A permission prompt that MUST raise its card: the card is answered Allow
/// once and the reply returned (the caller frees).
fn askedOnCard(live: *AgentSession, tool_name: []const u8, input_json: []const u8) ![]u8 {
    var call: BridgeCall = .{ .live = live, .tool_name = tool_name, .input_json = input_json };
    try call.start();
    defer call.deinit();
    const card = (try nextCard(live, &call)) orelse return error.NoCard;
    switch (card) {
        .permission => |id| {
            defer allocator.free(id);
            try live.answerPermission(id, .{ .allow = .{} });
        },
        .question => |id| {
            allocator.free(id);
            return error.QuestionCardInsteadOfApproval;
        },
    }
    return call.finish();
}

/// The bridge's reply for a prompt that must NOT raise a card: run on this
/// thread with a watcher denying any card that appears, so a failure is a
/// wrong answer (`error.CardRaised`) and never a hang.
fn answeredWithoutCard(live: *AgentSession, tool_name: []const u8, input_json: []const u8) ![]u8 {
    const Watch = struct {
        live: *AgentSession,
        done: std.atomic.Value(bool) = .init(false),
        carded: bool = false,

        fn run(self: *@This()) void {
            while (!self.done.load(.acquire)) {
                const events = self.live.poll(allocator) catch return;
                defer self.live.freeEvents(allocator, events);
                for (events) |event| switch (event) {
                    .permission_request => |request| {
                        self.carded = true;
                        self.live.answerPermission(request.id, .{ .deny = .{ .message = "a card came up" } }) catch {};
                    },
                    else => {},
                };
                std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
            }
        }
    };
    var watch: Watch = .{ .live = live };
    const thread = try std.Thread.spawn(.{}, Watch.run, .{&watch});
    const handler = live.approveHandler();
    const reply = handler.call(handler.ctx, allocator, .{ .tool_name = tool_name, .input_json = input_json, .tool_use_id = "toolu_direct" });
    watch.done.store(true, .release);
    thread.join();
    const text = try reply;
    if (watch.carded) {
        allocator.free(text);
        return error.CardRaised;
    }
    return text;
}

fn isAllow(reply: []const u8) bool {
    return std.mem.indexOf(u8, reply, "\"behavior\":\"allow\"") != null;
}

fn isDeny(reply: []const u8) bool {
    return std.mem.indexOf(u8, reply, "\"behavior\":\"deny\"") != null;
}

/// What the chat is told was applied without a card, then empties it.
fn expectSaid(live: *AgentSession, labels: []const []const u8) !void {
    const said = try live.takeChosenStyles(allocator);
    defer allocator.free(said);
    try expectEqual(labels.len, said.len);
    for (labels, said) |label, line| try expectEqualStrings(label, line);
}

test "a set_art_style naming the look the person picked on the question card runs with no card, the chat is told, and the store is untouched, whichever CLI asks" {
    for (agent.api.offered_providers) |provider| {
        if (!agent.capabilitiesOf(provider).exact_calls) continue;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        {
            const live = try fixture.session(provider);
            defer live.destroy();
            try askTheQuestion(live, picked("Toon, with outlines"));

            const reply = try answeredWithoutCard(live, set_art_style, "{\"style\":\"toon\"}");
            defer allocator.free(reply);
            try expect(isAllow(reply));
            // The call runs with the agent's own arguments.
            try expect(std.mem.indexOf(u8, reply, "\"style\":\"toon\"") != null);
            try expectSaid(live, &.{"Toon"});
            // The engine's name for the tool works as well as the CLI's.
            const bare = try answeredWithoutCard(live, "set_art_style", "{\"style\":\"toon\"}");
            defer allocator.free(bare);
            try expect(isAllow(bare));
            try expectSaid(live, &.{"Toon"});

            // Never "Always allow": nothing reached the store, nothing the
            // session remembers as always allowed, nothing told as such.
            try expect(!fixture.storeAllows("set_art_style"));
            try expect(!live.alwaysAllows(.of("set_art_style")));
            const auto = try live.takeAutoAllowed(allocator);
            defer {
                for (auto) |name| allocator.free(name);
                allocator.free(auto);
            }
            try expectEqual(@as(usize, 0), auto.len);
        }
        // The editor restarts: the choice was this session's, so the same
        // request asks on its card.
        const next = try fixture.session(provider);
        defer next.destroy();
        const reply = try askedOnCard(next, set_art_style, "{\"style\":\"toon\"}");
        defer allocator.free(reply);
        try expect(isAllow(reply));
        try expectSaid(next, &.{});
        try expect(!fixture.storeAllows("set_art_style"));
    }
}

test "the person's own words count as their choice: a look typed instead of an option runs with no card" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const live = try fixture.session(.codex);
    defer live.destroy();
    try askTheQuestion(live, picked("Low-poly" ++ ask_ops.own_words_joiner ++ "actually, make it painterly"));
    const reply = try answeredWithoutCard(live, set_art_style, "{\"style\":\"painterly\"}");
    defer allocator.free(reply);
    try expect(isAllow(reply));
    try expectSaid(live, &.{"Painterly"});
}

test "the answers are kept before they are handed over: a hand-over that fails still leaves the choice standing" {
    // **Found as a flake** (gate16, "the journey's chosen look", 2026-11-12,
    // a loaded machine): `answerQuestion` handed the answers to the agent and
    // only then kept them, so the agent's next `set_art_style` could reach the
    // approve bridge first and raise the card the person had already answered.
    // The order is not observable without a timing race, but its other half
    // is: with the hand-over first, a hand-over that fails (the bridge stopped
    // waiting on this request) returned before the answers were kept, and the
    // person's pick was lost.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const live = try fixture.session(.claude);
    defer live.destroy();
    if (live.answerQuestion("no-such-request", picked("Toon, with outlines"))) |_| {} else |_| {}
    const reply = try answeredWithoutCard(live, set_art_style, "{\"style\":\"toon\"}");
    defer allocator.free(reply);
    try expect(isAllow(reply));
    try expectSaid(live, &.{"Toon"});
}

test "a look the person did not pick still asks on its card, and so does any style before a question" {
    for (agent.api.offered_providers) |provider| {
        if (!agent.capabilitiesOf(provider).exact_calls) continue;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const live = try fixture.session(provider);
        defer live.destroy();

        // No question yet: nothing was chosen.
        const early = try askedOnCard(live, set_art_style, "{\"style\":\"low_poly\"}");
        defer allocator.free(early);
        try expect(isAllow(early));

        try askTheQuestion(live, picked("Low-poly"));
        // Toon was on the card, but the person picked Low-poly.
        const other = try askedOnCard(live, set_art_style, "{\"style\":\"toon\"}");
        defer allocator.free(other);
        try expect(isAllow(other));
        // `none` is never a choice, nor a name that is no style.
        const none = try askedOnCard(live, set_art_style, "{\"style\":\"none\"}");
        defer allocator.free(none);
        const unknown = try askedOnCard(live, set_art_style, "{\"style\":\"low poly\"}");
        defer allocator.free(unknown);
        try expectSaid(live, &.{});
        // The chosen one still runs.
        const chosen = try answeredWithoutCard(live, set_art_style, "{\"style\":\"low_poly\"}");
        defer allocator.free(chosen);
        try expect(isAllow(chosen));
        try expectSaid(live, &.{"Low poly"});
    }
}

test "another tool after a question asks on its card as before, whatever its arguments say" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const live = try fixture.session(.claude);
    defer live.destroy();
    try askTheQuestion(live, picked("Toon, with outlines"));
    const lua = try askedOnCard(live, "mcp__zigame__run_lua", "{\"source\":\"-- toon\",\"style\":\"toon\"}");
    defer allocator.free(lua);
    try expect(isAllow(lua));
    const component = try askedOnCard(live, "mcp__zigame__set_component", "{\"style\":\"toon\"}");
    defer allocator.free(component);
    try expect(isAllow(component));
    try expectSaid(live, &.{});
    try expect(!fixture.storeAllows("run_lua"));
}

test "a read-only turn still refuses a style the person chose, without a card" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const live = try fixture.session(.claude);
    defer live.destroy();
    try askTheQuestion(live, picked("Toon, with outlines"));
    live.read_only_turn.store(true, .release);
    defer live.read_only_turn.store(false, .release);
    const reply = try answeredWithoutCard(live, set_art_style, "{\"style\":\"toon\"}");
    defer allocator.free(reply);
    try expect(isDeny(reply));
    try expectSaid(live, &.{});
}
