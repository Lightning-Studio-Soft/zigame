//! The signing ops through a real `Session`: `set_signing` writes the
//! person's own file — never the project — `get_signing` reads it back and
//! `test_signing` signs a scratch program with it. Since the rule
//! of 2026-09-27 the agent may write it too, through a tool the person
//! approves each time. The MCP half is `mcp/signing_tool_tests.zig`. Core
//! tier; every setup is a file in the sandbox (`Session.signing_config`).
const std = @import("std");
const api = @import("../ops/api.zig");
const agent_api = @import("../agent/api.zig");
const ops_mod = @import("../ops/ops.zig");
const signing = @import("signing.zig");
const check_mod = @import("signing_check.zig");
const support = @import("signing_test_support.zig");
const folder_walk = @import("../util/folder_walk.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const thumbprint = "0123456789ABCDEF0123456789ABCDEF01234567";

test "set_signing writes the person's own file, never the project, and get_signing reads it back" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;

    try session.ops().setSigning("{\"windows\":{\"thumbprint\":\"" ++ thumbprint ++ "\"}}");
    try expect(exists(fixture.config));
    // Nothing named signing.json anywhere under the project.
    var project = try std.Io.Dir.cwd().openDir(io, fixture.root, .{ .iterate = true });
    defer project.close(io);
    var walker = try project.walk(allocator);
    defer folder_walk.end(&walker, io);
    while (try walker.next(io)) |entry| try expect(!std.mem.eql(u8, entry.basename, signing.file_name));

    const json = try session.ops().getSigning(allocator);
    defer allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    try expectEqualStrings("ok", parsed.value.object.get("file").?.string);
    try expectEqualStrings(fixture.config, parsed.value.object.get("config_path").?.string);
    const windows = parsed.value.object.get("windows").?.object;
    try expect(windows.get("configured").?.bool);
    try expectEqualStrings("certificate store", windows.get("method").?.string);
    try expectEqualStrings(thumbprint, windows.get("certificate").?.string);
}

test "set_signing refuses a password, a broken rule and a stray shape, and keeps what was there" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    try ops.setSigning("{\"windows\":{\"thumbprint\":\"" ++ thumbprint ++ "\"}}");
    const before = try std.Io.Dir.cwd().readFileAlloc(io, fixture.config, allocator, .limited(1 << 16));
    defer allocator.free(before);

    try expectError(error.InvalidField, ops.setSigning("{\"windows\":{\"password\":\"hunter2\"}}"));
    try expectError(error.InvalidField, ops.setSigning("{\"windows\":{\"thumbprint\":\"not hex\"}}"));
    try expectError(error.InvalidJson, ops.setSigning("[1,2]"));
    try expectError(error.InvalidJson, ops.setSigning("{\"linux\":{}}"));

    const after = try std.Io.Dir.cwd().readFileAlloc(io, fixture.config, allocator, .limited(1 << 16));
    defer allocator.free(after);
    try expectEqualStrings(before, after);
    try expect(std.mem.indexOf(u8, after, "hunter2") == null);
}

test "the agent reads signing freely, and writes or tests it only through tools the person approves each time" {
    // The the rule on D27 (2026-09-27): "the agent may propose and write
    // that configuration through a tool the person approves".
    const read = findTool("get_signing") orelse return error.NoGetSigning;
    try expect(!read.mutates and !read.requires_user_interaction);
    const write = findTool("set_signing") orelse return error.NoSetSigningTool;
    try expect(write.mutates and write.requires_user_interaction);
    const check = findTool("test_signing") orelse return error.NoTestSigningTool;
    try expect(check.requires_user_interaction);
    for (api.forbidden_tool_names) |name| try expect(!std.mem.eql(u8, name, "set_signing"));
    // …and taking it out took nothing else with it: the person's own stay.
    for ([_][]const u8{ "upload_release", "connect_itch", "discard_play_changes", "delete_scene", "rollback" }) |person_only| {
        var forbidden = false;
        for (api.forbidden_tool_names) |name| forbidden = forbidden or std.mem.eql(u8, name, person_only);
        if (!forbidden) std.debug.print("{s} is no longer forbidden as a tool\n", .{person_only});
        try expect(forbidden);
    }
    // Never pre-approved for any provider: every call is a card.
    for (agent_api.engine_tool_names) |name| {
        try expect(!std.mem.eql(u8, name, "set_signing"));
        try expect(!std.mem.eql(u8, name, "test_signing"));
    }
    // The tool's schema holds no password and no program to run: those are
    // the person's alone (`signing.agentProblem`).
    try expect(std.mem.indexOf(u8, write.input_schema, "\"password\"") == null);
    for (signing.tool_fields) |field| {
        var needle: [32]u8 = undefined;
        try expect(std.mem.indexOf(u8, write.input_schema, try std.fmt.bufPrint(&needle, "\"{s}\"", .{field})) == null);
    }
}

test "test_signing signs a scratch program in the project's .zigame with the session's setup, and leaves nothing behind" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var fakes = try support.FakeTools.init(allocator, io, fixture.root);
    defer fakes.deinit(allocator);
    const signtool = try fakes.path(allocator, "signtool");
    defer allocator.free(signtool);
    var patch: std.Io.Writer.Allocating = .init(allocator);
    defer patch.deinit();
    try std.json.Stringify.value(.{ .windows = .{ .thumbprint = thumbprint, .signtool = signtool } }, .{}, &patch.writer);
    const ops = fixture.session.ops();
    // Nothing set up yet: the answer says so, and nothing ran.
    {
        const json = try ops.testSigning(allocator);
        defer allocator.free(json);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer parsed.deinit();
        const expected: []const u8 = switch (check_mod.Platform.host()) {
            .other => "not_here",
            else => "not_set_up",
        };
        try expectEqualStrings(expected, parsed.value.object.get("outcome").?.string);
    }
    if (check_mod.Platform.host() != .windows) return error.SkipZigTest;

    try ops.setSigning(patch.written());
    const json = try ops.testSigning(allocator);
    defer allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    try expectEqualStrings("passed", parsed.value.object.get("outcome").?.string);
    const calls = try fakes.calls(allocator, io);
    defer support.freeCalls(allocator, calls);
    try expectEqual(@as(usize, 2), calls.len);
    const signed = calls[0][calls[0].len - 1];
    const scratch_dir = try std.fs.path.join(allocator, &.{ fixture.root, ".zigame", "signing-test" });
    defer allocator.free(scratch_dir);
    try expect(std.mem.startsWith(u8, signed, scratch_dir));
    try expect(!exists(scratch_dir));
}

fn findTool(name: []const u8) ?api.Tool {
    for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
    }
    return null;
}

test "a session's signing setup is what a build is handed: its override, else the person's own" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const pointed = fixture.session.signingSetup();
    try expectEqualStrings(fixture.config, pointed.source.file);
    fixture.session.signing_config = null;
    try expect(fixture.session.signingSetup().source == .user);
}

test "adversarial: set_signing refuses a .pfx inside the project even through .. or mixed slashes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const pfx = try std.fs.path.join(allocator, &.{ fixture.root, "studio.pfx" });
    defer allocator.free(pfx);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = pfx, .data = "fake pfx" });

    // Direct path inside project.root.
    var direct: std.Io.Writer.Allocating = .init(allocator);
    defer direct.deinit();
    try std.json.Stringify.value(.{ .windows = .{ .pfx = pfx, .pfx_password_env = "SIGN_PW" } }, .{}, &direct.writer);
    try expectError(error.InvalidField, fixture.session.ops().setSigning(direct.written()));

    // Via `..` climbing out and back into `proj`.
    const parent = std.fs.path.dirname(fixture.root).?;
    const base = std.fs.path.basename(fixture.root);
    const detour = try std.fmt.allocPrint(allocator, "{s}/other/../{s}/studio.pfx", .{ parent, base });
    defer allocator.free(detour);
    var indirect: std.Io.Writer.Allocating = .init(allocator);
    defer indirect.deinit();
    try std.json.Stringify.value(.{ .windows = .{ .pfx = detour, .pfx_password_env = "SIGN_PW" } }, .{}, &indirect.writer);
    try expectError(error.InvalidField, fixture.session.ops().setSigning(indirect.written()));
}

fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// A project, a session on it, and a signing file outside it.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    config: []u8,
    session: *ops_mod.Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        const config = try std.fs.path.join(allocator, &.{ buffer[0..length], "config", "zigame", signing.file_name });
        errdefer allocator.free(config);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, io, root);
        session.signing_config = config;
        return .{ .tmp = tmp, .root = root, .config = config, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        allocator.free(self.config);
        self.tmp.cleanup();
    }
};
