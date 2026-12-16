//! The person's doors to what they always allow (`permission_ops.zig`):
//! the list for the OPEN project only, a Remove and "Ask again for
//! everything" that the next prompt honours, none of it reachable from the
//! MCP listener's thread or as a tool — and the store is a file in the test's
//! sandbox, never the person's own.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const permissions = @import("../project/permissions.zig");
const permission_ops = @import("permission_ops.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    store_file: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        const store_file = try std.fs.path.join(allocator, &.{ buffer[0..length], "config", "permissions.json" });
        errdefer allocator.free(store_file);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "game", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, io, root);
        session.permissions_file = store_file;
        return .{ .tmp = tmp, .root = root, .store_file = store_file, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.store_file);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn allow(self: *Fixture, key: permissions.Key) !void {
        try expect(permissions.remember(allocator, io, self.store_file, self.session.project.root, key));
    }
};

test "list shows what the open project always allows, newest first, and nothing of another project's" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    {
        var empty = try fixture.session.ops().listPermissions(allocator);
        defer empty.deinit();
        try expectEqual(@as(usize, 0), empty.tools.len);
        try expectEqualStrings(fixture.store_file, empty.file);
    }
    try fixture.allow(.of("mcp__zigame__destroy"));
    try fixture.allow(.{ .tool = "project_spawn_wave", .digest = 0xabc });
    try expect(permissions.remember(allocator, io, fixture.store_file, "D:\\somewhere\\else", .of("run_lua")));
    var listed = try fixture.session.ops().listPermissions(allocator);
    defer listed.deinit();
    try expectEqual(@as(usize, 2), listed.tools.len);
    try expectEqualStrings("project_spawn_wave", listed.tools[0].tool);
    try expectEqualStrings("0000000000000abc", listed.tools[0].digest);
    try expectEqualStrings("destroy", listed.tools[1].tool);
    try expectEqualStrings("", listed.tools[1].digest);
    try expect(listed.tools[1].allowed_at > 0);
}

test "remove and reset forget for this project only, and the next prompt asks again" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.allow(.of("mcp__zigame__destroy"));
    try fixture.allow(.of("mcp__zigame__run_lua"));
    try fixture.allow(.of("Bash"));
    try expect(permissions.remember(allocator, io, fixture.store_file, "D:\\somewhere\\else", .of("run_lua")));

    // Either CLI's name for a tool, or the engine's.
    try expect(try fixture.session.ops().removePermission(.{ .tool = "mcp__zigame__run_lua" }));
    try expect(!try fixture.session.ops().removePermission(.{ .tool = "run_lua" }));
    try expect(!permissions.allowsIn(allocator, io, fixture.store_file, fixture.session.project.root, .of("run_lua")));
    try expect(permissions.allowsIn(allocator, io, fixture.store_file, fixture.session.project.root, .of("destroy")));

    try expectEqual(@as(u32, 2), try fixture.session.ops().resetPermissions());
    try expectEqual(@as(u32, 0), try fixture.session.ops().resetPermissions());
    try expect(!permissions.allowsIn(allocator, io, fixture.store_file, fixture.session.project.root, .of("Bash")));
    // Another project's answers are not this project's to reset.
    try expect(permissions.allowsIn(allocator, io, fixture.store_file, "D:\\somewhere\\else", .of("run_lua")));
}

test "none of it is an agent's: not a tool, not proxied to the MCP listener's thread" {
    for ([_][]const u8{ "list_permissions", "remove_permission", "reset_permissions" }) |name| {
        var forbidden = false;
        for (api.forbidden_tool_names) |entry| forbidden = forbidden or std.mem.eql(u8, entry, name);
        try expect(forbidden);
        for (api.tools) |tool| try expect(!std.mem.eql(u8, tool.name, name));
    }
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.allow(.of("mcp__zigame__destroy"));
    // The mailbox's proxy is what another thread holds: it answers NotSupported.
    const proxied = fixture.session.threadSafeOps();
    try std.testing.expectError(error.NotSupported, proxied.listPermissions(allocator));
    try std.testing.expectError(error.NotSupported, proxied.removePermission(.{ .tool = "destroy" }));
    try std.testing.expectError(error.NotSupported, proxied.resetPermissions());
    try expect(permissions.allowsIn(allocator, io, fixture.store_file, fixture.session.project.root, .of("destroy")));
}

test "with no store file the list says so and the writers refuse, without touching anything" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // A test build has no per-user file unless ZIGAME_PERMISSIONS names one.
    var environ = permissions.readEnviron(allocator) orelse return;
    defer environ.deinit();
    if (environ.get(permissions.override_variable) != null) return error.SkipZigTest;
    fixture.session.permissions_file = null;
    var listed = try fixture.session.ops().listPermissions(allocator);
    defer listed.deinit();
    try expectEqualStrings("", listed.file);
    try expectEqual(@as(usize, 0), listed.tools.len);
    try std.testing.expectError(error.NotSupported, fixture.session.ops().removePermission(.{ .tool = "destroy" }));
    try std.testing.expectError(error.NotSupported, fixture.session.ops().resetPermissions());
}

test "a / command's own confirmation remembers and reads the same store, a project tool only with its digest" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expect(!permission_ops.alwaysAllows(fixture.session, .of("destroy")));
    try expect(permission_ops.remember(fixture.session, .of("destroy")));
    try expect(permission_ops.alwaysAllows(fixture.session, .of("destroy")));
    try expect(permission_ops.alwaysAllows(fixture.session, .of("mcp__zigame__destroy")));
    // What the agent's card remembered is the same answer.
    try expect(permissions.allowsIn(allocator, io, fixture.store_file, fixture.session.project.root, .of("destroy")));
    try expect(!permission_ops.remember(fixture.session, .{ .tool = "project_spawn_wave" }));
    try expect(permission_ops.remember(fixture.session, .{ .tool = "project_spawn_wave", .digest = 5 }));
    try expect(!permission_ops.alwaysAllows(fixture.session, .{ .tool = "project_spawn_wave", .digest = 6 }));
}

// ─── D49 ─────────────────────────────────────────────────────────────────────

test "Add puts a tool on either list, for this project or every project, and the list shows both with where they hold" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    try expectEqual(api.PermissionAdded.added, try ops.addPermission(.{ .tool = "mcp__zigame__run_lua" }));
    try expectEqual(api.PermissionAdded.already, try ops.addPermission(.{ .tool = "run_lua" }));
    try expectEqual(api.PermissionAdded.added, try ops.addPermission(.{ .tool = "WebFetch", .all_projects = true }));
    try expectEqual(api.PermissionAdded.added, try ops.addPermission(.{ .tool = "Bash", .kind = .deny }));
    try expectEqual(api.PermissionAdded.added, try ops.addPermission(.{ .tool = "fetch_asset", .kind = .deny, .all_projects = true }));
    // Never remembered, a project tool by hand, a name that is no name: refused.
    try expectEqual(api.PermissionAdded.refused, try ops.addPermission(.{ .tool = "ExitPlanMode" }));
    try expectEqual(api.PermissionAdded.refused, try ops.addPermission(.{ .tool = "AskUserQuestion", .kind = .deny }));
    try expectEqual(api.PermissionAdded.refused, try ops.addPermission(.{ .tool = "project_spawn_wave" }));
    try expectEqual(api.PermissionAdded.refused, try ops.addPermission(.{ .tool = "" }));

    var listed = try ops.listPermissions(allocator);
    defer listed.deinit();
    try expectEqual(@as(usize, 2), listed.tools.len);
    try expectEqualStrings("run_lua", listed.tools[0].tool);
    try expect(!listed.tools[0].all_projects);
    try expectEqualStrings("WebFetch", listed.tools[1].tool);
    try expect(listed.tools[1].all_projects);
    try expectEqual(@as(usize, 2), listed.denied.len);
    try expectEqualStrings("Bash", listed.denied[0].tool);
    try expect(!listed.denied[0].all_projects);
    try expectEqualStrings("fetch_asset", listed.denied[1].tool);
    try expect(listed.denied[1].all_projects);
    try expect(!listed.bypass);

    // Remove from the list it is on; the next prompt asks again.
    try expect(try ops.removePermission(.{ .tool = "Bash", .kind = .deny }));
    try expect(!try ops.removePermission(.{ .tool = "WebFetch" }));
    try expect(try ops.removePermission(.{ .tool = "WebFetch", .all_projects = true }));
    try expectEqual(permissions.Answer.ask, permissions.decideIn(allocator, io, fixture.store_file, fixture.session.project.root, .of("Bash")));
}

test "the switch turns on only in a trusted project, is the person's alone, and a project.json key turns nothing on" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    // A key in the project's own files is a stranger's: it does nothing.
    try fixture.session.project.writeFile("project.json", "{\"name\":\"game\",\"agent\":{\"bypass\":true,\"dangerously_skip_permissions\":true,\"permission_mode\":\"bypassPermissions\"}}");
    var before = try ops.listPermissions(allocator);
    try expect(!before.bypass);
    before.deinit();
    try expect(!permissions.bypassIn(allocator, io, fixture.store_file, fixture.session.project.root));

    fixture.session.trusted = false;
    try expectEqual(api.BypassAnswer.untrusted, try ops.setPermissionBypass(true));
    try expect(!permissions.bypassIn(allocator, io, fixture.store_file, fixture.session.project.root));
    fixture.session.trusted = true;
    try expectEqual(api.BypassAnswer.on, try ops.setPermissionBypass(true));
    var listed = try ops.listPermissions(allocator);
    try expect(listed.bypass);
    try expect(listed.trusted);
    listed.deinit();
    // Off is always allowed, trusted or not.
    fixture.session.trusted = false;
    try expectEqual(api.BypassAnswer.off, try ops.setPermissionBypass(false));
    try expect(!permissions.bypassIn(allocator, io, fixture.store_file, fixture.session.project.root));

    for ([_][]const u8{ "add_permission", "remove_permission", "set_permission_bypass" }) |name| {
        var forbidden = false;
        for (api.forbidden_tool_names) |entry| forbidden = forbidden or std.mem.eql(u8, entry, name);
        try expect(forbidden);
        for (api.tools) |tool| try expect(!std.mem.eql(u8, tool.name, name));
    }
    const proxied = fixture.session.threadSafeOps();
    try std.testing.expectError(error.NotSupported, proxied.setPermissionBypass(true));
    try std.testing.expectError(error.NotSupported, proxied.addPermission(.{ .tool = "Bash" }));
    try std.testing.expectError(error.NotSupported, proxied.removePermission(.{ .tool = "Bash" }));
}
