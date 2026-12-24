//! The per-user store of "Always allow" answers (`permissions.zig`): a
//! tool asks until it is always allowed, per project; a project tool per file
//! digest; the file survives a reload and forgets on Remove and "Ask again for
//! everything"; a corrupt file is a log line and an empty store; the bridge,
//! the plan card and a question are never remembered — and the store is a file
//! of the test's own, never the person's.
const std = @import("std");
const builtin = @import("builtin");
const permissions = @import("permissions.zig");
const tool_table = @import("../ops/api/tool_table.zig");
const whole_file_testing = @import("../util/whole_file_testing.zig");

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const expectError = testing.expectError;

const Scratch = struct {
    tmp: testing.TmpDir,
    file: []u8,

    fn init() !Scratch {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        return .{ .tmp = tmp, .file = try std.fs.path.join(allocator, &.{ buffer[0..length], "config", "permissions.json" }) };
    }

    fn deinit(self: *Scratch) void {
        allocator.free(self.file);
        self.tmp.cleanup();
    }

    fn write(self: *Scratch, text: []const u8) !void {
        try self.tmp.dir.createDirPath(io, "config");
        try self.tmp.dir.writeFile(io, .{ .sub_path = "config/permissions.json", .data = text });
    }
};

const game = if (builtin.os.tag == .windows) "D:\\games\\Bounce" else "/home/me/games/bounce";
const other_game = if (builtin.os.tag == .windows) "D:\\games\\Other" else "/home/me/games/other";

test "a tool asks until it is always allowed, in that project only, whichever CLI named it" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try expect(!permissions.allowsIn(allocator, io, scratch.file, game, .of("mcp__zigame__destroy")));
    try expect(permissions.remember(allocator, io, scratch.file, game, .of("mcp__zigame__destroy")));
    // Claude Code and Codex's hook say mcp__zigame__destroy, Codex's stream
    // zigame__destroy: one tool, one answer.
    try expect(permissions.allowsIn(allocator, io, scratch.file, game, .of("mcp__zigame__destroy")));
    try expect(permissions.allowsIn(allocator, io, scratch.file, game, .of("zigame__destroy")));
    try expect(permissions.allowsIn(allocator, io, scratch.file, game, .of("destroy")));
    // Another tool, another project: still asks.
    try expect(!permissions.allowsIn(allocator, io, scratch.file, game, .of("mcp__zigame__save_scene")));
    try expect(!permissions.allowsIn(allocator, io, scratch.file, other_game, .of("mcp__zigame__destroy")));
    // A CLI's own tool keeps its own name, exactly: Bash is not BashOutput.
    try expect(permissions.remember(allocator, io, scratch.file, game, .of("Bash")));
    try expect(permissions.allowsIn(allocator, io, scratch.file, game, .of("Bash")));
    try expect(!permissions.allowsIn(allocator, io, scratch.file, game, .of("BashOutput")));
    // No file at all (a machine with no config directory): nothing is.
    try expect(!permissions.allowsIn(allocator, io, null, game, .of("destroy")));
    try expect(!permissions.remember(allocator, io, null, game, .of("destroy")));
}

test "a project tool is allowed for the file digest it was allowed at, and asks again once the file changes" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    const approved: permissions.Key = .{ .tool = "project_spawn_wave", .digest = 0x0123_4567_89ab_cdef };
    try expect(permissions.remember(allocator, io, scratch.file, game, approved));
    try expect(permissions.allowsIn(allocator, io, scratch.file, game, approved));
    // The agent edits tools/waves.lua: what was approved is not what would run.
    try expect(!permissions.allowsIn(allocator, io, scratch.file, game, .{ .tool = "project_spawn_wave", .digest = 0x0123_4567_89ab_cdee }));
    // A project tool with no digest (one the engine could not find) is never
    // answered and never remembered.
    try expect(!permissions.allowsIn(allocator, io, scratch.file, game, .{ .tool = "project_spawn_wave" }));
    try expect(!permissions.remember(allocator, io, scratch.file, game, .{ .tool = "project_other" }));
    // Allowing it again at the new digest replaces the old answer, not adds one.
    try expect(permissions.remember(allocator, io, scratch.file, game, .{ .tool = "project_spawn_wave", .digest = 7 }));
    var store = permissions.loadFile(allocator, io, scratch.file);
    defer store.deinit();
    try expectEqual(@as(usize, 1), store.toolsOf(game).len);
    try expectEqualStrings("0000000000000007", store.toolsOf(game)[0].digest);
}

test "the answers survive a reload, newest first, and Remove and Ask again for everything forget them" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try expect(permissions.remember(allocator, io, scratch.file, game, .of("mcp__zigame__destroy")));
    try expect(permissions.remember(allocator, io, scratch.file, game, .of("mcp__zigame__run_lua")));
    try expect(permissions.remember(allocator, io, scratch.file, other_game, .of("mcp__zigame__build_native")));
    {
        var reloaded = permissions.loadFile(allocator, io, scratch.file);
        defer reloaded.deinit();
        const tools = reloaded.toolsOf(game);
        try expectEqual(@as(usize, 2), tools.len);
        try expectEqualStrings("run_lua", tools[0].tool);
        try expectEqualStrings("destroy", tools[1].tool);
        try expect(tools[0].allowed_at > 0);
    }
    // Remove takes either spelling of the name.
    try expect(try permissions.forget(allocator, io, scratch.file, game, "mcp__zigame__run_lua"));
    try expect(!try permissions.forget(allocator, io, scratch.file, game, "run_lua"));
    try expect(!permissions.allowsIn(allocator, io, scratch.file, game, .of("run_lua")));
    try expect(permissions.allowsIn(allocator, io, scratch.file, game, .of("destroy")));
    // Ask again for everything: this project only.
    try expectEqual(@as(usize, 1), try permissions.forgetAll(allocator, io, scratch.file, game));
    try expectEqual(@as(usize, 0), try permissions.forgetAll(allocator, io, scratch.file, game));
    try expect(!permissions.allowsIn(allocator, io, scratch.file, game, .of("destroy")));
    try expect(permissions.allowsIn(allocator, io, scratch.file, other_game, .of("build_native")));
}

test "an answer keeps what the person answers in another zigame at that moment" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    const Answer = struct {
        file: []const u8,
        kind: enum { allow, deny, skip, forget },

        pub fn run(self: @This(), own: std.Io) !void {
            const memory = std.heap.page_allocator;
            const done = switch (self.kind) {
                .allow => permissions.remember(memory, own, self.file, game, .of("mcp__zigame__run_lua")),
                .deny => try permissions.denyIn(memory, own, self.file, game, "mcp__zigame__build_native", .project),
                .skip => blk: {
                    try permissions.setBypassIn(memory, own, self.file, game, true);
                    break :blk true;
                },
                .forget => try permissions.forget(memory, own, self.file, game, "destroy"),
            };
            if (!done) return error.NotWritten;
        }
    };
    var other = permissions.Store.init(allocator);
    defer other.deinit();
    try other.allow(game, .of("mcp__zigame__destroy"), 7);
    try other.allow(other_game, .of("mcp__zigame__destroy"), 8);
    const theirs = try other.encode(allocator);
    defer allocator.free(theirs);
    for ([_]@FieldType(Answer, "kind"){ .allow, .deny, .skip, .forget }) |kind| {
        try whole_file_testing.whileAnotherWrites(io, scratch.file, theirs, Answer{ .file = scratch.file, .kind = kind });
        // Theirs is there, and so is this one.
        try expect(permissions.allowsIn(allocator, io, scratch.file, other_game, .of("destroy")));
        try expectEqual(kind == .allow, permissions.allowsIn(allocator, io, scratch.file, game, .of("run_lua")));
        try expectEqual(kind == .deny, permissions.deniesIn(allocator, io, scratch.file, game, "build_native"));
        try expectEqual(kind == .skip, permissions.bypassIn(allocator, io, scratch.file, game));
        try expectEqual(kind != .forget, permissions.allowsIn(allocator, io, scratch.file, game, .of("destroy")));
    }
}

test "a Windows project is the same project in either case and either separator" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var store = permissions.Store.init(allocator);
    defer store.deinit();
    try store.allow("D:\\Games\\Bounce", .of("destroy"), 1);
    try expect(store.allows("d:/games/bounce/", .of("destroy")));
}

test "a corrupt file is a log line and an empty store, never a crash; a record that could over-match is not read" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try scratch.write("{\"projects\": [ {\"path\": ");
    try expect(!permissions.allowsIn(allocator, io, scratch.file, game, .of("destroy")));
    try scratch.write("not json at all");
    try expect(!permissions.allowsIn(allocator, io, scratch.file, game, .of("destroy")));
    try scratch.write("{\"projects\": 5}");
    try expect(!permissions.allowsIn(allocator, io, scratch.file, game, .of("destroy")));
    // A hand-edited project tool with no digest could match any file: left out.
    const planted = try std.json.Stringify.valueAlloc(allocator, .{ .projects = .{.{ .path = game, .tools = .{
        .{ .tool = "project_spawn_wave" },
        .{ .tool = "project_count_things", .digest = "not-hex" },
        .{ .tool = "" },
        .{ .tool = "destroy", .allowed_at = 5 },
    } }} }, .{});
    defer allocator.free(planted);
    try scratch.write(planted);
    var store = permissions.loadFile(allocator, io, scratch.file);
    defer store.deinit();
    try expectEqual(@as(usize, 1), store.toolsOf(game).len);
    try expectEqualStrings("destroy", store.toolsOf(game)[0].tool);
    try expect(!store.allows(game, .{ .tool = "project_spawn_wave", .digest = 0 }));
    // Writing over a corrupt file starts it again cleanly.
    try scratch.write("{broken");
    try expect(permissions.remember(allocator, io, scratch.file, game, .of("save_scene")));
    try expect(permissions.allowsIn(allocator, io, scratch.file, game, .of("save_scene")));
}

test "the bridge, the plan card and a question are never remembered, even from a planted file" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    for ([_][]const u8{ "mcp__zigame__approve", "zigame__approve", "ExitPlanMode", "AskUserQuestion" }) |name| {
        try expect(!permissions.isRememberable(.of(name)));
        try expect(!permissions.remember(allocator, io, scratch.file, game, .of(name)));
    }
    const planted = try std.json.Stringify.valueAlloc(allocator, .{ .projects = .{.{ .path = game, .tools = .{
        .{ .tool = "approve" },
        .{ .tool = "ExitPlanMode" },
        .{ .tool = "AskUserQuestion" },
    } }} }, .{});
    defer allocator.free(planted);
    try scratch.write(planted);
    try expect(!permissions.allowsIn(allocator, io, scratch.file, game, .of("mcp__zigame__approve")));
    try expect(!permissions.allowsIn(allocator, io, scratch.file, game, .of("ExitPlanMode")));
    try expect(!permissions.allowsIn(allocator, io, scratch.file, game, .of("AskUserQuestion")));
}

test "toolKey takes off the engine server's prefix of either CLI and nothing else" {
    try expectEqualStrings("destroy", permissions.toolKey("mcp__zigame__destroy"));
    try expectEqualStrings("destroy", permissions.toolKey("zigame__destroy"));
    try expectEqualStrings("project_wave__boss", permissions.toolKey("mcp__zigame__project_wave__boss"));
    try expectEqualStrings("Bash", permissions.toolKey("Bash"));
    try expectEqualStrings("mcp__other__destroy", permissions.toolKey("mcp__other__destroy"));
    try expect(permissions.isProjectTool("project_spawn_wave"));
    try expect(!permissions.isProjectTool("project_"));
    try expect(!permissions.isProjectTool("destroy"));
}

test "the file lives in the per-user config folder, and a test build never reads or writes the person's own" {
    const windows = builtin.os.tag == .windows;
    const path = permissions.defaultPathWith(allocator, .{ .app_data = if (windows) "C:\\Users\\me\\AppData\\Roaming" else null, .home = if (windows) null else "/home/me" }).?;
    defer allocator.free(path);
    try expect(std.mem.endsWith(u8, path, if (windows) "zigame\\permissions.json" else "zigame/permissions.json"));
    try expect(permissions.defaultPathWith(allocator, .{}) == null);
    var environ = permissions.readEnviron(allocator) orelse return;
    defer environ.deinit();
    if (environ.get(permissions.override_variable) != null) return error.SkipZigTest;
    try expectEqual(@as(?[]u8, null), permissions.filePath(allocator));
}

// ─── D49: Add, every project, Always denied, skipping every prompt ──────────

test "an Always allow for every project answers in a second project; a project tool never goes to every project" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try expect(permissions.rememberIn(allocator, io, scratch.file, game, .of("Bash"), .all_projects));
    try expect(permissions.allowsIn(allocator, io, scratch.file, game, .of("Bash")));
    try expect(permissions.allowsIn(allocator, io, scratch.file, other_game, .of("Bash")));
    // A project tool is for one project's file at one digest: never everywhere.
    try expect(!permissions.rememberIn(allocator, io, scratch.file, game, .{ .tool = "project_spawn_wave", .digest = 7 }, .all_projects));
    try expect(!permissions.allowsIn(allocator, io, scratch.file, other_game, .{ .tool = "project_spawn_wave", .digest = 7 }));
    // The every-project list is its own: removing it for this project alone leaves it.
    try expect(!try permissions.forgetRule(allocator, io, scratch.file, game, "Bash", .allow, .project));
    try expect(permissions.allowsIn(allocator, io, scratch.file, game, .of("Bash")));
    try expect(try permissions.forgetRule(allocator, io, scratch.file, game, "Bash", .allow, .all_projects));
    try expect(!permissions.allowsIn(allocator, io, scratch.file, other_game, .of("Bash")));
}

test "an Always denied tool is denied without a card, wins over an allow, and survives a reload" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try expectEqual(permissions.Answer.ask, permissions.decideIn(allocator, io, scratch.file, game, .of("mcp__zigame__run_lua")));
    try expect(permissions.remember(allocator, io, scratch.file, game, .of("run_lua")));
    try expectEqual(permissions.Answer.allow, permissions.decideIn(allocator, io, scratch.file, game, .of("mcp__zigame__run_lua")));
    try expect(try permissions.denyIn(allocator, io, scratch.file, game, "zigame__run_lua", .project));
    // Deny wins over the allow beside it, whichever CLI names it.
    try expectEqual(permissions.Answer.deny, permissions.decideIn(allocator, io, scratch.file, game, .of("mcp__zigame__run_lua")));
    try expect(!permissions.allowsIn(allocator, io, scratch.file, game, .of("run_lua")));
    try expect(permissions.deniesIn(allocator, io, scratch.file, game, "run_lua"));
    // Another project still asks; a deny for every project reaches it.
    try expectEqual(permissions.Answer.ask, permissions.decideIn(allocator, io, scratch.file, other_game, .of("Bash")));
    try expect(try permissions.denyIn(allocator, io, scratch.file, game, "Bash", .all_projects));
    try expectEqual(permissions.Answer.deny, permissions.decideIn(allocator, io, scratch.file, other_game, .of("Bash")));
    // A project tool is denied by name, at every digest.
    try expect(try permissions.denyIn(allocator, io, scratch.file, game, "project_spawn_wave", .project));
    try expectEqual(permissions.Answer.deny, permissions.decideIn(allocator, io, scratch.file, game, .{ .tool = "project_spawn_wave", .digest = 9 }));
    // Reloaded from disk, the same answers.
    var store = permissions.loadFile(allocator, io, scratch.file);
    defer store.deinit();
    try expectEqual(@as(usize, 2), store.deniedOf(game).len);
    try expectEqual(@as(usize, 1), store.deniedOf("").len);
    try expectEqual(permissions.Answer.deny, store.decide(other_game, .of("Bash")));
    // Taking the deny back: the allow under it answers again.
    try expect(try permissions.forgetRule(allocator, io, scratch.file, game, "run_lua", .deny, .project));
    try expectEqual(permissions.Answer.allow, permissions.decideIn(allocator, io, scratch.file, game, .of("run_lua")));
}

test "the bridge, the plan card and a question can be neither denied nor skipped" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    for (permissions.never_remembered) |name| {
        try expectError(error.NotRememberable, permissions.denyIn(allocator, io, scratch.file, game, name, .project));
        try expect(!permissions.deniesIn(allocator, io, scratch.file, game, name));
    }
    const planted = try std.json.Stringify.valueAlloc(allocator, .{ .version = 1, .projects = .{.{
        .path = game,
        .denied = .{ .{ .tool = "ExitPlanMode" }, .{ .tool = "Bash", .denied_at = 5 } },
        .bypass = true,
    }} }, .{});
    defer allocator.free(planted);
    try scratch.write(planted);
    try expect(!permissions.deniesIn(allocator, io, scratch.file, game, "ExitPlanMode"));
    try expect(permissions.deniesIn(allocator, io, scratch.file, game, "Bash"));
    try expect(permissions.bypassIn(allocator, io, scratch.file, game));
    // Skipping every prompt never answers them either.
    try expect(!permissions.skippable("ExitPlanMode"));
    try expect(!permissions.skippable("mcp__zigame__approve"));
    try expect(!permissions.skippable("AskUserQuestion"));
    try expect(permissions.skippable("Bash"));
    try expect(permissions.skippable("mcp__zigame__run_lua"));
}

test "skipping every prompt is per project, off by default, and kept only in the per-user file" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try expect(!permissions.bypassIn(allocator, io, scratch.file, game));
    try permissions.setBypassIn(allocator, io, scratch.file, game, true);
    try expect(permissions.bypassIn(allocator, io, scratch.file, game));
    try expect(!permissions.bypassIn(allocator, io, scratch.file, other_game));
    // A record that holds only the switch is still a record (survives a reload).
    var store = permissions.loadFile(allocator, io, scratch.file);
    try expect(store.bypass(game));
    store.deinit();
    // "Ask again for everything" forgets what is allowed, never turns the switch on or off.
    _ = try permissions.forgetAll(allocator, io, scratch.file, game);
    try expect(permissions.bypassIn(allocator, io, scratch.file, game));
    try permissions.setBypassIn(allocator, io, scratch.file, game, false);
    try expect(!permissions.bypassIn(allocator, io, scratch.file, game));
    // No file: never on.
    try expect(!permissions.bypassIn(allocator, io, null, game));
}

test "every save moves the generation, so a running agent can follow a change" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    const before = permissions.generation();
    try permissions.setBypassIn(allocator, io, scratch.file, game, true);
    try expect(permissions.generation() != before);
}

test "the spawn policy names the switch and every denied tool, the project's and every project's" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    _ = try permissions.denyIn(allocator, io, scratch.file, game, "Bash", .project);
    _ = try permissions.denyIn(allocator, io, scratch.file, game, "mcp__zigame__fetch_asset", .all_projects);
    try permissions.setBypassIn(allocator, io, scratch.file, game, true);
    var policy = permissions.policyIn(allocator, io, scratch.file, game);
    defer policy.deinit(allocator);
    try expect(policy.bypass);
    try expectEqual(@as(usize, 2), policy.denied.len);
    try expect(policy.denies("Bash"));
    try expect(policy.denies("fetch_asset"));
    try expect(!policy.denies("run_lua"));
    var other = permissions.policyIn(allocator, io, scratch.file, other_game);
    defer other.deinit(allocator);
    try expect(!other.bypass);
    try expectEqual(@as(usize, 1), other.denied.len);
    try expect(policy.signature() != other.signature());
}

test "isDryRun: the engine's own merge_lane with plan true, once, as JSON's true, and nothing else" {
    const gpa = std.testing.allocator;
    try std.testing.expect(permissions.isDryRun(gpa, "mcp__zigame__merge_lane", "{\"name\":\"sky\",\"plan\":true}"));
    try std.testing.expect(permissions.isDryRun(gpa, "zigame__merge_lane", "{\"plan\": true, \"name\": \"sky\"}"));
    const no = [_][2][]const u8{
        .{ "mcp__zigame__merge_lane", "{\"plan\":\"true\"}" },
        .{ "mcp__zigame__merge_lane", "{\"plan\":1}" },
        .{ "mcp__zigame__merge_lane", "{\"plan\":false}" },
        .{ "mcp__zigame__merge_lane", "{\"plan\":null}" },
        .{ "mcp__zigame__merge_lane", "{\"plan\":true,\"plan\":false}" },
        .{ "mcp__zigame__merge_lane", "{\"plan\":false,\"plan\":true}" },
        .{ "mcp__zigame__merge_lane", "{\"plan\":true,\"plan\":true}" },
        .{ "mcp__zigame__merge_lane", "{\"plan\":true,\"pl\\u0061n\":false}" },
        .{ "mcp__zigame__merge_lane", "{\"choices\":{\"plan\":true}}" },
        .{ "mcp__zigame__merge_lane", "[{\"plan\":true}]" },
        .{ "mcp__zigame__merge_lane", "true" },
        .{ "mcp__zigame__merge_lane", "\"{\\\"plan\\\":true}\"" },
        .{ "mcp__zigame__merge_lane", "{\"plan\":true} {\"plan\":false}" },
        .{ "mcp__zigame__merge_lane", "{\"plan\":true" },
        .{ "mcp__zigame__merge_lane", "" },
        .{ "mcp__zigame__merge_lane_", "{\"plan\":true}" },
        .{ "mcp__zigame__destroy", "{\"plan\":true}" },
        .{ "mcp__zigame__call_project_tool", "{\"name\":\"merge_lane\",\"plan\":true}" },
        .{ "mcp__other__merge_lane", "{\"plan\":true}" },
        .{ "merge_lane", "{\"plan\":true}" },
        .{ "Bash", "{\"plan\":true}" },
    };
    for (no) |call| {
        if (!permissions.isDryRun(gpa, call[0], call[1])) continue;
        std.debug.print("taken for a dry run: {s} {s}\n", .{ call[0], call[1] });
        return error.TakenForADryRun;
    }
}

test "an answer given to a tool before it was renamed is the renamed tool's: a deny denies it, an allow allows it" {
    // Made up: nothing real is renamed.
    const renamed = [_]tool_table.Tool{
        .{ .name = "remove_everything", .was = &.{.{ .name = "wipe", .since = "1.2.0" }}, .description = "", .input_schema = "{}", .mutates = true },
        .{ .name = "look_around", .was = &.{.{ .name = "survey", .since = "1.2.0" }}, .description = "", .input_schema = "{}", .mutates = false },
    };
    const file = try std.fmt.allocPrint(allocator,
        \\{{"version":1,"projects":[{{"path":{f},"tools":[{{"tool":"survey","allowed_at":5}}],"denied":[{{"tool":"wipe","denied_at":6}}]}}]}}
    , .{std.json.fmt(game, .{})});
    defer allocator.free(file);
    const pretended = tool_table.pretend(&renamed);
    defer _ = tool_table.pretend(pretended);
    var store = permissions.decode(allocator, file);
    defer store.deinit();
    for ([_][]const u8{ "remove_everything", "wipe", "mcp__zigame__remove_everything", "zigame__wipe" }) |name| {
        try expectEqual(permissions.Answer.deny, store.decide(game, .of(name)));
    }
    for ([_][]const u8{ "look_around", "survey", "mcp__zigame__look_around" }) |name| {
        try expectEqual(permissions.Answer.allow, store.decide(game, .of(name)));
    }
    // The file is written with the names of today.
    const written = try store.encode(allocator);
    defer allocator.free(written);
    try expect(std.mem.indexOf(u8, written, "\"remove_everything\"") != null);
    try expect(std.mem.indexOf(u8, written, "\"look_around\"") != null);
    try expect(std.mem.indexOf(u8, written, "\"wipe\"") == null and std.mem.indexOf(u8, written, "\"survey\"") == null);
}
