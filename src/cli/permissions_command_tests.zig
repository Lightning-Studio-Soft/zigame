//! `zigame permissions <dir> ls | add | deny | rm | reset | bypass` on a real Session: what
//! the person always allows in the project is listed in words or as JSON,
//! `rm` makes one tool ask again and says so, a tool that was not there is
//! exit 1, and `reset` forgets the project's answers — against a store file
//! in the test's sandbox, never the person's own.
const std = @import("std");
const permissions_command = @import("permissions_command.zig");
const ops_mod = @import("../ops/ops.zig");
const permissions = @import("../project/permissions.zig");

const Session = ops_mod.Session;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;
const io = std.testing.io;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    store_file: []u8,
    session: *Session,
    arena: std.heap.ArenaAllocator,
    output: std.Io.Writer.Allocating,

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
        return .{ .tmp = tmp, .root = root, .store_file = store_file, .session = session, .arena = .init(allocator), .output = .init(allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.output.deinit();
        self.arena.deinit();
        self.session.deinit();
        allocator.free(self.store_file);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn run(self: *Fixture, action: permissions_command.Action) !u8 {
        self.output.clearRetainingCapacity();
        return permissions_command.run(self.arena.allocator(), self.session.ops(), action, &self.output.writer);
    }

    fn said(self: *Fixture) []const u8 {
        return self.output.written();
    }
};

test "ls says nothing is always allowed, then lists each tool with when, and --json is the same list" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expectEqual(permissions_command.exit_ok, try fixture.run(.{ .ls = .{} }));
    try expect(std.mem.indexOf(u8, fixture.said(), "Nothing is always allowed in this project") != null);

    try expect(permissions.remember(allocator, io, fixture.store_file, fixture.session.project.root, .of("mcp__zigame__destroy")));
    try expect(permissions.remember(allocator, io, fixture.store_file, fixture.session.project.root, .{ .tool = "project_spawn_wave", .digest = 0xfeed }));
    try expectEqual(permissions_command.exit_ok, try fixture.run(.{ .ls = .{} }));
    const text = fixture.said();
    try expect(std.mem.indexOf(u8, text, "Always allowed (kept for you in") != null);
    try expect(std.mem.indexOf(u8, text, "  destroy  this project  20") != null);
    try expect(std.mem.indexOf(u8, text, "project_spawn_wave") != null);
    try expect(std.mem.indexOf(u8, text, "000000000000feed") != null);
    try expect(std.mem.indexOf(u8, text, "UTC") != null);

    try expectEqual(permissions_command.exit_ok, try fixture.run(.{ .ls = .{ .json = true } }));
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, fixture.said(), .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?.array.items;
    try expectEqual(@as(usize, 2), tools.len);
    try expectEqualStrings("project_spawn_wave", tools[0].object.get("tool").?.string);
    try expectEqualStrings("000000000000feed", tools[0].object.get("digest").?.string);
    try expectEqualStrings("destroy", tools[1].object.get("tool").?.string);
    try expect(tools[1].object.get("digest") == null);
    try expectEqualStrings(fixture.store_file, parsed.value.object.get("file").?.string);
}

test "rm makes one tool ask again, a tool that was not there is exit 1, and reset forgets them all" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "mcp__zigame__destroy", "mcp__zigame__run_lua", "Bash" }) |tool| {
        try expect(permissions.remember(allocator, io, fixture.store_file, fixture.session.project.root, .of(tool)));
    }
    try expectEqual(permissions_command.exit_ok, try fixture.run(.{ .rm = "run_lua" }));
    try expectEqualStrings("run_lua asks again, from its next call.\n", fixture.said());
    try expect(!permissions.allowsIn(allocator, io, fixture.store_file, fixture.session.project.root, .of("run_lua")));

    try expectEqual(permissions_command.exit_failure, try fixture.run(.{ .rm = "run_lua" }));
    try expect(std.mem.indexOf(u8, fixture.said(), "was neither always allowed nor always denied") != null);

    try expectEqual(permissions_command.exit_ok, try fixture.run(.reset));
    try expectEqualStrings("2 tools ask again, from their next call.\n", fixture.said());
    try expect(!permissions.allowsIn(allocator, io, fixture.store_file, fixture.session.project.root, .of("destroy")));
    try expectEqual(permissions_command.exit_ok, try fixture.run(.reset));
    try expect(std.mem.startsWith(u8, fixture.said(), "Nothing was always allowed"));
}

test "a time reads as a UTC date and minute" {
    var buffer: [32]u8 = undefined;
    // 2026-09-27 14:05:00 UTC.
    try expectEqualStrings("2026-09-27 14:05 UTC", permissions_command.when(&buffer, 1790517900));
    try expectEqualStrings("at an unknown time", permissions_command.when(&buffer, 0));
}

// ─── D49 ─────────────────────────────────────────────────────────────────────

test "add and deny put a tool on a list, here or for every project; rm takes it off; ls shows all of it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expectEqual(permissions_command.exit_ok, try fixture.run(.{ .add = .{ .tool = "mcp__zigame__run_lua" } }));
    try expectEqualStrings("run_lua is always allowed in this project: the agent runs it without asking.\n", fixture.said());
    try expectEqual(permissions_command.exit_ok, try fixture.run(.{ .add = .{ .tool = "WebFetch", .all_projects = true } }));
    try expectEqualStrings("WebFetch is always allowed in every project: the agent runs it without asking.\n", fixture.said());
    try expectEqual(permissions_command.exit_ok, try fixture.run(.{ .deny = .{ .tool = "Bash" } }));
    try expectEqualStrings("Bash is always denied in this project: the agent is refused it without a card, and told why.\n", fixture.said());
    try expectEqual(permissions_command.exit_failure, try fixture.run(.{ .deny = .{ .tool = "ExitPlanMode" } }));
    try expect(std.mem.indexOf(u8, fixture.said(), "always asks") != null);
    try expectEqual(permissions.Answer.deny, permissions.decideIn(allocator, io, fixture.store_file, fixture.session.project.root, .of("Bash")));

    try expectEqual(permissions_command.exit_ok, try fixture.run(.{ .ls = .{} }));
    const listing = fixture.said();
    try expect(std.mem.indexOf(u8, listing, "run_lua") != null);
    try expect(std.mem.indexOf(u8, listing, "WebFetch") != null);
    try expect(std.mem.indexOf(u8, listing, "every project") != null);
    try expect(std.mem.indexOf(u8, listing, "Always denied") != null);
    try expect(std.mem.indexOf(u8, listing, "Every permission prompt is asked") != null);

    try expectEqual(permissions_command.exit_ok, try fixture.run(.{ .ls = .{ .json = true } }));
    try expect(std.mem.indexOf(u8, fixture.said(), "\"denied\"") != null);
    try expect(std.mem.indexOf(u8, fixture.said(), "\"bypass\": false") != null);

    // rm takes a tool off this project's lists (allow and deny alike).
    try expectEqual(permissions_command.exit_ok, try fixture.run(.{ .rm = "Bash" }));
    try expectEqual(permissions.Answer.ask, permissions.decideIn(allocator, io, fixture.store_file, fixture.session.project.root, .of("Bash")));
    try expectEqual(permissions_command.exit_failure, try fixture.run(.{ .rm = "WebFetch" }));
    try expectEqual(permissions_command.exit_ok, try fixture.run(.{ .rm_all_projects = "WebFetch" }));
}

test "bypass on refuses an untrusted project and says to trust it first; on and off say plainly what they did" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.session.trusted = false;
    try expectEqual(permissions_command.exit_failure, try fixture.run(.{ .bypass = true }));
    try expect(std.mem.indexOf(u8, fixture.said(), "trust it first") != null);
    try expect(!permissions.bypassIn(allocator, io, fixture.store_file, fixture.session.project.root));
    fixture.session.trusted = true;
    try expectEqual(permissions_command.exit_ok, try fixture.run(.{ .bypass = true }));
    try expect(std.mem.indexOf(u8, fixture.said(), "Every permission prompt is skipped in this project") != null);
    try expect(std.mem.indexOf(u8, fixture.said(), "Shell commands") != null);
    try expect(permissions.bypassIn(allocator, io, fixture.store_file, fixture.session.project.root));
    try expectEqual(permissions_command.exit_ok, try fixture.run(.{ .ls = .{} }));
    try expect(std.mem.indexOf(u8, fixture.said(), "Every permission prompt is SKIPPED") != null);
    try expectEqual(permissions_command.exit_ok, try fixture.run(.{ .bypass = false }));
    try expect(std.mem.indexOf(u8, fixture.said(), "asks again") != null);
    try expect(!permissions.bypassIn(allocator, io, fixture.store_file, fixture.session.project.root));
}
