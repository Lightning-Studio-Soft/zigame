//! The signing tools through the MCP door, on a real session: the agent
//! reads whether this machine signs builds — and the text on what unsigned
//! builds meet — and, since the rule, writes the
//! setup through `set_signing`, which the person approves for every call and
//! which never names a program to run. The ops themselves are
//! `package/signing_ops_tests.zig`; every setup here is a file in the test's
//! sandbox (`Session.signing_config`), never the person's own.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const agent_api = @import("../agent/api.zig");
const codex = @import("../agent/codex.zig");
const gemini = @import("../agent/gemini.zig");
const antigravity = @import("../agent/antigravity.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

const thumbprint = "0123456789ABCDEF0123456789ABCDEF01234567";

test "get_signing tells the agent whether this machine signs, in the words players meet" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.session.ops().setSigning("{\"macos\":{\"identity\":\"Developer ID Application: Jane Doe (TEAM123456)\",\"notary_profile\":\"zigame-notary\"}}");

    const reply = try fixture.call("get_signing", null, false);
    try expect(!reply.failed);
    const status = try std.json.parseFromSlice(std.json.Value, fixture.arena(), reply.text, .{});
    const macos = status.value.object.get("macos").?.object;
    try expect(macos.get("configured").?.bool);
    try expect(macos.get("notarize").?.bool);
    try expectEqualStrings("Developer ID Application: Jane Doe (TEAM123456)", macos.get("certificate").?.string);
    try expect(!status.value.object.get("windows").?.object.get("configured").?.bool);
    // The text the agent can explain to a person, from the one place it lives.
    try expect(std.mem.indexOf(u8, reply.text, "Run anyway") != null);
}

test "set_signing writes the person's own setup once approved, and answers what a build would now do" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const reply = try fixture.call("set_signing", "{\"windows\":{\"thumbprint\":\"" ++ thumbprint ++ "\"}}", false);
    if (reply.failed) std.debug.print("set_signing: {s}\n", .{reply.text});
    try expect(!reply.failed);
    try expect(std.mem.indexOf(u8, reply.text, "never the project") != null);
    try expect(std.mem.indexOf(u8, reply.text, "\"certificate store\"") != null);
    const saved = try fixture.readConfig();
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, thumbprint) != null);
    try expect(!fixture.session.project.exists("signing.json"));

    // A partial patch: macOS joins, Windows stays; a null platform goes.
    _ = try fixture.call("set_signing", "{\"macos\":{\"identity\":\"Developer ID Application: Jane Doe (TEAM123456)\"}}", false);
    const both = try fixture.readConfig();
    defer allocator.free(both);
    try expect(std.mem.indexOf(u8, both, thumbprint) != null and std.mem.indexOf(u8, both, "Jane Doe") != null);
    _ = try fixture.call("set_signing", "{\"macos\":null}", false);
    const windows_only = try fixture.readConfig();
    defer allocator.free(windows_only);
    try expect(std.mem.indexOf(u8, windows_only, "Jane Doe") == null);
}

test "set_signing refuses a password, a tool to run and a broken rule, and the setup stays as it was" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.session.ops().setSigning("{\"windows\":{\"thumbprint\":\"" ++ thumbprint ++ "\"}}");
    const before = try fixture.readConfig();
    defer allocator.free(before);

    const password = try fixture.call("set_signing", "{\"windows\":{\"pfx_password\":\"hunter2\"}}", false);
    try expect(password.failed);
    const not_hex = try fixture.call("set_signing", "{\"windows\":{\"thumbprint\":\"not hex\"}}", false);
    try expect(not_hex.failed);
    try expect(std.mem.indexOf(u8, not_hex.text, "40 hex digits") != null);
    // The program a build hands the .pfx password to is the person's to name.
    const tool = try fixture.call("set_signing", "{\"windows\":{\"signtool\":\"C:\\\\Users\\\\x\\\\Downloads\\\\signtool.exe\"}}", false);
    try expect(tool.failed);
    try expect(std.mem.indexOf(u8, tool.text, "windows.signtool") != null);
    const codesign = try fixture.call("set_signing", "{\"macos\":{\"identity\":\"x\",\"codesign\":\"/tmp/codesign\"}}", false);
    try expect(codesign.failed);
    try expect(std.mem.indexOf(u8, codesign.text, "macos.codesign") != null);
    try std.testing.expectError(error.InvalidParams, fixture.call("set_signing", "{\"signing\":{}}", false));

    const after = try fixture.readConfig();
    defer allocator.free(after);
    try expectEqualStrings(before, after);
    try expect(std.mem.indexOf(u8, after, "hunter2") == null);

    // Typed by the person (`/set_signing`), a tool path is theirs to set.
    const signtool = if (@import("builtin").os.tag == .windows) "C:\\\\tools\\\\signtool.exe" else "/opt/tools/signtool";
    const typed = try fixture.call("set_signing", "{\"windows\":{\"signtool\":\"" ++ signtool ++ "\"}}", true);
    if (typed.failed) std.debug.print("typed set_signing: {s}\n", .{typed.text});
    try expect(!typed.failed);
}

test "every signing write and test is a card the person answers: never pre-approved, refused in a read-only turn" {
    // The tool list the server advertises marks both as asking the person.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var document: std.Io.Writer.Allocating = .init(fixture.arena());
    var out: std.json.Stringify = .{ .writer = &document.writer };
    try tools.writeToolList(&out);
    const listed = try std.json.parseFromSlice(std.json.Value, fixture.arena(), document.written(), .{});
    var seen: usize = 0;
    for (listed.value.array.items) |entry| {
        const name = entry.object.get("name").?.string;
        if (!std.mem.eql(u8, name, "set_signing") and !std.mem.eql(u8, name, "test_signing")) continue;
        const meta = entry.object.get("_meta") orelse return error.NoInteractionMeta;
        try expect(meta.object.get("anthropic/requiresUserInteraction").?.bool);
        seen += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), seen);

    // No provider's allowlist pre-approves either.
    for (std.enums.values(agent_api.Provider)) |provider| {
        const allowed: []const []const u8 = switch (provider) {
            .claude => &agent_api.default_allowed_tools,
            .codex => &codex.default_allowed_tools,
            .gemini => &gemini.default_allowed_tools,
            .antigravity => &antigravity.default_allowed_tools,
        };
        for (allowed) |name| {
            try expect(std.mem.indexOf(u8, name, "set_signing") == null);
            try expect(std.mem.indexOf(u8, name, "test_signing") == null);
        }
    }

    // A read-only turn (Explain) refuses the write at the engine's own door.
    var gate: Gate = .{};
    const refused = try fixture.callGated("set_signing", "{\"windows\":{\"thumbprint\":\"" ++ thumbprint ++ "\"}}", &gate);
    try expect(refused.failed);
    try expect(std.mem.indexOf(u8, refused.text, "read-only") != null);
    try expect(!exists(fixture.config));
}

test "test_signing answers the outcome of a scratch signature" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const reply = try fixture.call("test_signing", null, false);
    try expect(!reply.failed);
    const parsed = try std.json.parseFromSlice(std.json.Value, fixture.arena(), reply.text, .{});
    const outcome = parsed.value.object.get("outcome").?.string;
    try expect(std.mem.eql(u8, outcome, "not_set_up") or std.mem.eql(u8, outcome, "not_here"));
    try expect(parsed.value.object.get("summary").?.string.len > 0);
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

const Gate = struct {
    fn refuses(ctx: *anyopaque, name: []const u8) bool {
        _ = ctx;
        return tools.mutates(name);
    }
};

const Reply = struct {
    text: []const u8,
    failed: bool,
};

fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// A project, a session on it, and a signing file outside it (absent until
/// something writes it).
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    config: []u8,
    session: *ops_mod.Session,
    arena_state: *std.heap.ArenaAllocator,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        const config = try std.fs.path.join(allocator, &.{ buffer[0..length], "config", "signing.json" });
        errdefer allocator.free(config);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, io, root);
        errdefer session.deinit();
        session.signing_config = config;
        const arena_state = try allocator.create(std.heap.ArenaAllocator);
        arena_state.* = .init(allocator);
        return .{ .tmp = tmp, .root = root, .config = config, .session = session, .arena_state = arena_state };
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        allocator.destroy(self.arena_state);
        self.session.deinit();
        allocator.free(self.root);
        allocator.free(self.config);
        self.tmp.cleanup();
    }

    fn arena(self: *Fixture) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn readConfig(self: *Fixture) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(io, self.config, allocator, .limited(1 << 16));
    }

    fn call(self: *Fixture, name: []const u8, arguments_json: ?[]const u8, person: bool) !Reply {
        return self.callWith(name, arguments_json, person, null);
    }

    fn callGated(self: *Fixture, name: []const u8, arguments_json: []const u8, gate: *Gate) !Reply {
        return self.callWith(name, arguments_json, false, .{ .ctx = gate, .refuses = Gate.refuses });
    }

    fn callWith(self: *Fixture, name: []const u8, arguments_json: ?[]const u8, person: bool, gate: ?tools.ToolGate) !Reply {
        const scratch = self.arena();
        const ctx: tools.Context = .{ .arena = scratch, .io = io, .ops = self.session.ops(), .project_dir = self.root, .person = person, .gate = gate };
        const arguments: ?std.json.ObjectMap = if (arguments_json) |text| (try std.json.parseFromSliceLeaky(std.json.Value, scratch, text, .{})).object else null;
        var document: std.Io.Writer.Allocating = .init(scratch);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        try tools.call(ctx, name, arguments, &out, &problem);
        const reply = try std.json.parseFromSliceLeaky(std.json.Value, scratch, document.written(), .{});
        return .{
            .text = reply.object.get("content").?.array.items[0].object.get("text").?.string,
            .failed = reply.object.get("isError") != null,
        };
    }
};
