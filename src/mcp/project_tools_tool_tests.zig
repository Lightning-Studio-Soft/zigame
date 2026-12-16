//! Project tools and packages through the MCP door: a `register_tool`
//! is listed by `tools/list` over real HTTP and a person-thread mailbox, the
//! agent's first call asks the person through the approve bridge (once per
//! file digest), a read-only turn refuses every one, arguments that do not fit
//! are the protocol's -32602 with the words, and the package tools answer in
//! sentences an agent can act on.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const server_mod = @import("server.zig");
const ops_mod = @import("../ops/ops.zig");
const project_tool_ops_tests = @import("../ops/project_tool_ops_tests.zig");

const Session = ops_mod.Session;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;
const io = std.testing.io;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "game", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.project.writeFile("tools/waves.lua", project_tool_ops_tests.waves_tool);
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// A stand-in for the editor's approval card: counts what it was asked (a
/// card) and answers what the test says. With `always`, it is the editor's
/// "Always allow" too: the first card's key is remembered, and a prompt with
/// that very key — tool AND digest — is answered without a card, as the
/// per-user store answers it (`AgentSession.alwaysAllows`).
const Person = struct {
    asked: usize = 0,
    last_tool: [96]u8 = undefined,
    last_tool_len: usize = 0,
    allow: bool = true,
    always: bool = false,
    remembered_tool: [64]u8 = undefined,
    remembered_len: usize = 0,
    remembered_digest: ?u64 = null,
    last_digest: ?u64 = null,

    fn handler(self: *Person) tools.ApproveHandler {
        return .{ .ctx = self, .call = answer };
    }

    fn lastTool(self: *const Person) []const u8 {
        return self.last_tool[0..self.last_tool_len];
    }

    fn answer(ctx: *anyopaque, arena: std.mem.Allocator, request: tools.ApprovalRequest) error{OutOfMemory}![]u8 {
        const self: *Person = @ptrCast(@alignCast(ctx));
        const key = request.key orelse @import("../project/permissions.zig").Key.of(request.tool_name);
        self.last_digest = key.digest;
        if (self.always and self.remembered_len > 0 and std.mem.eql(u8, self.remembered_tool[0..self.remembered_len], key.tool) and self.remembered_digest == key.digest) {
            return arena.dupe(u8, "{\"behavior\":\"allow\",\"updatedInput\":{}}");
        }
        self.asked += 1;
        self.last_tool_len = @min(request.tool_name.len, self.last_tool.len);
        @memcpy(self.last_tool[0..self.last_tool_len], request.tool_name[0..self.last_tool_len]);
        if (self.always and self.allow) {
            self.remembered_len = @min(key.tool.len, self.remembered_tool.len);
            @memcpy(self.remembered_tool[0..self.remembered_len], key.tool[0..self.remembered_len]);
            self.remembered_digest = key.digest;
        }
        return arena.dupe(u8, if (self.allow) "{\"behavior\":\"allow\",\"updatedInput\":{}}" else "{\"behavior\":\"deny\",\"message\":\"not now\"}");
    }
};

const Call = struct {
    reply: std.json.Value,

    fn isError(self: Call) bool {
        return if (self.reply.object.get("isError")) |flag| flag.bool else false;
    }

    fn text(self: Call) []const u8 {
        return self.reply.object.get("content").?.array.items[0].object.get("text").?.string;
    }
};

fn callTool(ctx: tools.Context, name: []const u8, arguments_json: []const u8, problem: *[]const u8) !Call {
    const arguments = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    try tools.call(ctx, name, arguments.object, &out, problem);
    return .{ .reply = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, document.written(), .{}) };
}

test "project tools are listed by tools/list over HTTP and the mailbox: after the built-ins, prefixed, asking first" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const server = try server_mod.Server.start(allocator, .{ .project_dir = fixture.root }, fixture.session.threadSafeOps());
    defer server.stop();

    const Client = struct {
        port: u16,
        done: std.atomic.Value(bool) = .init(false),
        body: std.ArrayList(u8) = .empty,
        failed: bool = false,

        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            var client: std.http.Client = .{ .allocator = allocator, .io = io };
            defer client.deinit();
            var url_buffer: [64]u8 = undefined;
            const url = std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/mcp", .{self.port}) catch unreachable;
            var response: std.Io.Writer.Allocating = .init(allocator);
            defer response.deinit();
            _ = client.fetch(.{
                .location = .{ .url = url },
                .method = .POST,
                .payload = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}",
                .keep_alive = false,
                .headers = .{ .content_type = .{ .override = "application/json" } },
                .extra_headers = &.{.{ .name = "accept", .value = "application/json" }},
                .response_writer = &response.writer,
            }) catch {
                self.failed = true;
                return;
            };
            self.body.appendSlice(allocator, response.written()) catch {
                self.failed = true;
            };
        }
    };
    var client: Client = .{ .port = server.port() };
    defer client.body.deinit(allocator);
    const thread = try std.Thread.spawn(.{}, Client.run, .{&client});
    // The listener asks the session through the mailbox; this thread is its owner.
    while (!client.done.load(.acquire)) {
        _ = fixture.session.pump();
        std.Thread.yield() catch {};
    }
    thread.join();
    try expect(!client.failed);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, client.body.items, .{});
    defer parsed.deinit();
    const listed = parsed.value.object.get("result").?.object.get("tools").?.array.items;
    try expectEqual(api.tools.len + 3, listed.len);
    // Every built-in first, in the table's order.
    for (api.tools, listed[0..api.tools.len]) |row, entry| {
        try expectEqualStrings(row.name, entry.object.get("name").?.string);
    }
    var wave: ?std.json.ObjectMap = null;
    for (listed[api.tools.len..]) |entry| {
        if (std.mem.eql(u8, entry.object.get("name").?.string, "project_spawn_wave")) wave = entry.object;
    }
    const found = wave orelse return error.ProjectToolNotListed;
    try expect(std.mem.startsWith(u8, found.get("description").?.string, "Project tool (tools/waves.lua): Spawn a wave"));
    try expectEqualStrings("object", found.get("inputSchema").?.object.get("type").?.string);
    try expectEqual(false, found.get("annotations").?.object.get("readOnlyHint").?.bool);
    try expectEqual(true, found.get("_meta").?.object.get("anthropic/requiresUserInteraction").?.bool);
}

test "Allow once is one call of a project tool: the next call asks again" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var person: Person = .{};
    var grants: tools.ProjectToolGrants = .{};
    const ctx: tools.Context = .{ .arena = arena_state.allocator(), .io = io, .ops = fixture.session.ops(), .project_dir = fixture.root, .approve = person.handler(), .grants = &grants };
    var problem: []const u8 = "";

    const first = try callTool(ctx, "project_spawn_wave", "{\"count\":2}", &problem);
    try expect(!first.isError());
    try expectEqualStrings("{\"kind\":\"slime\",\"spawned\":2}", first.text());
    try expectEqual(@as(usize, 1), person.asked);
    try expectEqualStrings("mcp__zigame__project_spawn_wave", person.lastTool());
    // The prompt is for the tool AT the digest of the file that registered it.
    const listed = try fixture.session.ops().listProjectTools(arena_state.allocator());
    try expectEqual(listed.find("spawn_wave").?.digest, person.last_digest.?);

    // ⚠ Until D33 this call ran unasked: the approval lasted the server's
    // lifetime, which is not what a person means by "Allow once".
    const second = try callTool(ctx, "project_spawn_wave", "{\"count\":1}", &problem);
    try expect(!second.isError());
    try expectEqual(@as(usize, 2), person.asked);
    // Another tool is another approval, even from the same file.
    _ = try callTool(ctx, "call_project_tool", "{\"name\":\"count_things\"}", &problem);
    try expectEqual(@as(usize, 3), person.asked);
}

test "Always allow covers a project tool at its file digest, and an edited file asks again" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var person: Person = .{ .always = true };
    var grants: tools.ProjectToolGrants = .{};
    const ctx: tools.Context = .{ .arena = arena_state.allocator(), .io = io, .ops = fixture.session.ops(), .project_dir = fixture.root, .approve = person.handler(), .grants = &grants };
    var problem: []const u8 = "";

    _ = try callTool(ctx, "project_spawn_wave", "{\"count\":1}", &problem);
    try expectEqual(@as(usize, 1), person.asked);
    // From the store, both doors: no card.
    const again = try callTool(ctx, "project_spawn_wave", "{\"count\":1}", &problem);
    try expect(!again.isError());
    _ = try callTool(ctx, "call_project_tool", "{\"name\":\"spawn_wave\",\"arguments\":{\"count\":1}}", &problem);
    // …and the CLI's own prompt for the generic door names the same key.
    _ = try callTool(ctx, "approve", "{\"tool_name\":\"mcp__zigame__call_project_tool\",\"input\":{\"name\":\"spawn_wave\",\"arguments\":{\"count\":1}},\"tool_use_id\":\"t1\"}", &problem);
    try expectEqual(@as(usize, 1), person.asked);

    // The agent edits the tool's file: what was approved is not what would run.
    try fixture.session.project.writeFile("tools/waves.lua", project_tool_ops_tests.waves_tool ++ "-- edited\n");
    _ = try callTool(ctx, "project_spawn_wave", "{\"count\":1}", &problem);
    try expectEqual(@as(usize, 2), person.asked);
}

test "a denied approval, or no one to ask, runs nothing" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var problem: []const u8 = "";
    const before = fixture.session.stateDigest();

    var person: Person = .{ .allow = false };
    var grants: tools.ProjectToolGrants = .{};
    const asked: tools.Context = .{ .arena = arena_state.allocator(), .io = io, .ops = fixture.session.ops(), .project_dir = fixture.root, .approve = person.handler(), .grants = &grants };
    const denied = try callTool(asked, "project_spawn_wave", "{\"count\":2}", &problem);
    try expect(denied.isError());
    try expectEqualStrings("the person did not allow the project tool \"spawn_wave\": not now", denied.text());

    const headless: tools.Context = .{ .arena = arena_state.allocator(), .io = io, .ops = fixture.session.ops(), .project_dir = fixture.root };
    const unasked = try callTool(headless, "project_spawn_wave", "{\"count\":2}", &problem);
    try expect(std.mem.indexOf(u8, unasked.text(), "needs the person's approval") != null);
    try expect(unasked.isError());
    try expect(std.mem.indexOf(u8, unasked.text(), "no one to ask") != null);
    try expect(std.mem.indexOf(u8, unasked.text(), "zigame tool . spawn_wave") != null);
    try expectEqual(before, fixture.session.stateDigest());
}

test "when the CLI's own prompt allowed the tool, the call does not ask a second time" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var person: Person = .{};
    var grants: tools.ProjectToolGrants = .{};
    const ctx: tools.Context = .{ .arena = arena_state.allocator(), .io = io, .ops = fixture.session.ops(), .project_dir = fixture.root, .approve = person.handler(), .grants = &grants };
    var problem: []const u8 = "";
    // Claude Code's permission prompt for the generic door, naming the tool.
    _ = try callTool(ctx, "approve", "{\"tool_name\":\"mcp__zigame__call_project_tool\",\"input\":{\"name\":\"spawn_wave\",\"arguments\":{\"count\":1}},\"tool_use_id\":\"t1\"}", &problem);
    try expectEqual(@as(usize, 1), person.asked);
    const ran = try callTool(ctx, "call_project_tool", "{\"name\":\"spawn_wave\",\"arguments\":{\"count\":1}}", &problem);
    try expect(!ran.isError());
    try expectEqual(@as(usize, 1), person.asked);
    // …and for the prefixed name.
    _ = try callTool(ctx, "approve", "{\"tool_name\":\"mcp__zigame__project_count_things\",\"input\":{},\"tool_use_id\":\"t2\"}", &problem);
    _ = try callTool(ctx, "project_count_things", "{}", &problem);
    try expectEqual(@as(usize, 2), person.asked);
    // A tool whose own name has a `__` in it is still found in the prompt's
    // name (`mcp__zigame__project_wave__boss`): it asked twice before.
    try fixture.session.project.writeFile("tools/boss.lua",
        \\register_tool { name = "wave__boss", description = "A boss wave.", handler = function() return 1 end }
    );
    _ = try callTool(ctx, "approve", "{\"tool_name\":\"mcp__zigame__project_wave__boss\",\"input\":{},\"tool_use_id\":\"t3\"}", &problem);
    try expectEqual(@as(usize, 3), person.asked);
    const boss = try callTool(ctx, "project_wave__boss", "{}", &problem);
    try expect(!boss.isError());
    try expectEqual(@as(usize, 3), person.asked);
    // The pass was for that ONE call: a second one the CLI did not ask about
    // (a rule it keeps, a terminal client) asks through the bridge.
    _ = try callTool(ctx, "project_wave__boss", "{}", &problem);
    try expectEqual(@as(usize, 4), person.asked);
}

test "a read-only turn refuses every project tool; bad arguments are -32602 with the words; the person's own command never asks" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const Gate = struct {
        fn refuses(ctx: *anyopaque, name: []const u8) bool {
            _ = ctx;
            return tools.mutates(name);
        }
    };
    var unused: u8 = 0;
    var person: Person = .{};
    var grants: tools.ProjectToolGrants = .{};
    var problem: []const u8 = "";
    const explain: tools.Context = .{ .arena = arena_state.allocator(), .io = io, .ops = fixture.session.ops(), .project_dir = fixture.root, .approve = person.handler(), .grants = &grants, .gate = .{ .ctx = &unused, .refuses = Gate.refuses } };
    try expect(tools.mutates("project_count_things"));
    const refused = try callTool(explain, "project_count_things", "{}", &problem);
    try expect(refused.isError());
    try expectEqualStrings(tools.read_only_turn_refusal, refused.text());
    try expectEqual(@as(usize, 0), person.asked);

    const agent: tools.Context = .{ .arena = arena_state.allocator(), .io = io, .ops = fixture.session.ops(), .project_dir = fixture.root, .approve = person.handler(), .grants = &grants };
    try std.testing.expectError(error.InvalidParams, callTool(agent, "project_spawn_wave", "{\"count\":0}", &problem));
    try expectEqualStrings("argument \"count\" must be at least 1", problem);
    try std.testing.expectError(error.UnknownTool, callTool(agent, "project_nope", "{}", &problem));
    const unknown = try callTool(agent, "call_project_tool", "{\"name\":\"nope\"}", &problem);
    try expect(unknown.isError());
    const failed = try callTool(agent, "project_explode", "{}", &problem);
    try expect(failed.isError());
    try expectEqualStrings("tools/waves.lua:29: the arena is not set up", failed.text());

    var nobody: Person = .{};
    const typed: tools.Context = .{ .arena = arena_state.allocator(), .io = io, .ops = fixture.session.ops(), .project_dir = fixture.root, .approve = nobody.handler(), .person = true };
    const own = try callTool(typed, "call_project_tool", "{\"name\":\"spawn_wave\",\"arguments\":{\"count\":1}}", &problem);
    try expect(!own.isError());
    try expectEqual(@as(usize, 0), nobody.asked);
}

test "the package tools: add a carried package, list it, refuse a second add in words, remove it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const ctx: tools.Context = .{ .arena = arena_state.allocator(), .io = io, .ops = fixture.session.ops(), .project_dir = fixture.root };
    var problem: []const u8 = "";

    const added = try callTool(ctx, "add_package", "{\"url\":\"zigame:pickups\"}", &problem);
    try expect(!added.isError());
    try expect(std.mem.startsWith(u8, added.text(), "Added pickups 1.0.0 from zigame:pickups"));
    try expect(std.mem.indexOf(u8, added.text(), "packages/pickups/scripts/pickup.lua") != null);

    const listed = try callTool(ctx, "list_packages", "{}", &problem);
    const json = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), listed.text(), .{});
    const row = json.object.get("packages").?.array.items[0].object;
    try expectEqualStrings("pickups", row.get("name").?.string);
    try expectEqualStrings("ok", row.get("state").?.string);

    const again = try callTool(ctx, "add_package", "{\"url\":\"zigame:pickups\"}", &problem);
    try expect(again.isError());
    try expect(std.mem.startsWith(u8, again.text(), "PackageExists"));
    try expect(std.mem.indexOf(u8, again.text(), "zigame packages update pickups") != null);

    const removed = try callTool(ctx, "remove_package", "{\"name\":\"pickups\"}", &problem);
    try expect(!removed.isError());
    try expect(std.mem.startsWith(u8, removed.text(), "Removed pickups"));
}

test "in an untrusted project the agent sees no project tool, and a call is told why without anyone being asked" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // The editor's session on a folder the person opened without trusting
    // (docs/PRIVACY.md -> "Trusting a project").
    fixture.session.trusted = false;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var person: Person = .{};
    var grants: tools.ProjectToolGrants = .{};
    const ctx: tools.Context = .{ .arena = arena_state.allocator(), .io = io, .ops = fixture.session.ops(), .project_dir = fixture.root, .approve = person.handler(), .grants = &grants };
    var problem: []const u8 = "";

    const listed = try callTool(ctx, "list_project_tools", "{}", &problem);
    try expect(std.mem.indexOf(u8, listed.text(), "Trust this project") != null);
    try expect(std.mem.indexOf(u8, listed.text(), "spawn_wave") == null);
    for ([_][2][]const u8{ .{ "project_spawn_wave", "{\"count\":2}" }, .{ "call_project_tool", "{\"name\":\"spawn_wave\",\"arguments\":{\"count\":2}}" } }) |attempt| {
        const refused = try callTool(ctx, attempt[0], attempt[1], &problem);
        try expect(refused.isError());
        try expect(std.mem.indexOf(u8, refused.text(), "Trust this project") != null);
    }
    // Nothing ran, and nobody was asked to approve a tool that is not there.
    try expectEqual(@as(usize, 0), person.asked);
    try expectEqual(@as(usize, 0), fixture.session.project_tools.registrations.items.len);
}
