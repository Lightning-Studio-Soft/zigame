//! `write_publish_workflow` — "Publish from GitHub" (docs/PACKAGING.md)
//! — through the ops vtable, the one function the CLI, the MCP
//! tool and the `/publish` sheet's button all call. The workflow's own text is
//! `package/workflow_tests.zig`'s; this is the op's contract: the file lands in
//! the project, it is ONE `edit:` checkpoint, and the refusals.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const workflow = @import("../package/workflow.zig");
const rt = @import("../package/runtimes_tests.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const every_platform = [_]rt.Published{
    .{ .target = .windows_x86_64, .bytes = rt.windows_runtime },
    .{ .target = .linux_x86_64, .bytes = rt.linux_runtime },
    .{ .target = .macos_aarch64, .bytes = rt.macos_runtime },
};

test "write_publish_workflow writes the workflow into the project as one edit: checkpoint" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    try fixture.requireGit();
    const pin = try rt.manifestJson(&every_platform);
    defer allocator.free(pin);
    fixture.session.runtime_manifest_override = pin;

    const first = try fixture.ops().writePublishWorkflow(allocator, .{});
    defer Session.freePublishWorkflow(allocator, first);
    try expectEqualStrings(workflow.relative_path, first.path);
    try expectEqual(@as(usize, 3), first.targets.len);
    try expectEqualStrings("windows-x86_64", first.targets[0]);
    try expectEqual(@as(usize, 0), first.skipped.len);
    try expect(first.created);
    try expectEqual(@as(usize, 40), first.commit.len);
    try expectEqual(@as(u32, 1), first.files_changed);
    try expect(first.checkpoint_error == null);
    const subject = try fixture.git(&.{ "log", "-1", "--format=%s" });
    defer allocator.free(subject);
    try expectEqualStrings("edit: " ++ Session.publish_workflow_summary, subject);
    const text = try fixture.session.project.readFile(allocator, workflow.relative_path, 1 << 20);
    defer allocator.free(text);
    try expect(std.mem.startsWith(u8, text, workflow.marker));

    // The same request again changes nothing, so there is nothing to commit.
    const again = try fixture.ops().writePublishWorkflow(allocator, .{});
    defer Session.freePublishWorkflow(allocator, again);
    try expect(!again.created);
    try expectEqualStrings("", again.commit);

    // One platform only: a smaller file, a new checkpoint.
    const linux_only = try fixture.ops().writePublishWorkflow(allocator, .{ .targets = &.{"linux-x86_64"} });
    defer Session.freePublishWorkflow(allocator, linux_only);
    try expectEqual(@as(usize, 1), linux_only.targets.len);
    try expectEqualStrings("linux-x86_64", linux_only.targets[0]);
    try expectEqual(@as(usize, 40), linux_only.commit.len);
}

test "write_publish_workflow refuses while playing, with nothing pinned, for a platform without a runtime, and over a person's own workflow" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const linux_pin = try rt.manifestJson(&.{.{ .target = .linux_x86_64, .bytes = rt.linux_runtime }});
    defer allocator.free(linux_pin);
    fixture.session.runtime_manifest_override = linux_pin;

    try fixture.ops().setPlayState(.playing);
    try expectError(error.PlayInProgress, fixture.ops().writePublishWorkflow(allocator, .{}));
    try fixture.ops().setPlayState(.stopped);

    try expectError(error.NotSupported, fixture.ops().writePublishWorkflow(allocator, .{ .targets = &.{"macos-aarch64"} }));
    try expectError(error.InvalidField, fixture.ops().writePublishWorkflow(allocator, .{ .targets = &.{"linux-x64"} }));
    const empty_pin = try rt.manifestJson(&.{});
    defer allocator.free(empty_pin);
    fixture.session.runtime_manifest_override = empty_pin;
    try expectError(error.NotSupported, fixture.ops().writePublishWorkflow(allocator, .{}));
    try expect(!fixture.session.project.exists(workflow.relative_path));

    // A person's own workflow at that path is theirs: refused, untouched,
    // until the rewrite is forced (the CLI's --force; never the agent's).
    fixture.session.runtime_manifest_override = linux_pin;
    try fixture.session.project.writeFile(workflow.relative_path, "# my own release\nname: mine\n");
    try expectError(error.InvalidField, fixture.ops().writePublishWorkflow(allocator, .{}));
    const kept = try fixture.session.project.readFile(allocator, workflow.relative_path, 1 << 20);
    defer allocator.free(kept);
    try expectEqualStrings("# my own release\nname: mine\n", kept);
    const forced = try fixture.ops().writePublishWorkflow(allocator, .{ .force = true });
    defer Session.freePublishWorkflow(allocator, forced);
    try expectEqual(@as(usize, 1), forced.targets.len);
    try expectEqual(@as(usize, 2), forced.skipped.len);
    // No git in this project: the file is written and the answer says the
    // checkpoint could not be made, rather than failing the whole call.
    try expect(forced.checkpoint_error != null);
    try expectEqualStrings("", forced.commit);
}

test "write_publish_workflow with sign answers the repository secrets the person must set, and writes none" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const pin = try rt.manifestJson(&every_platform);
    defer allocator.free(pin);
    fixture.session.runtime_manifest_override = pin;

    const signed = try fixture.ops().writePublishWorkflow(allocator, .{ .sign = true });
    defer Session.freePublishWorkflow(allocator, signed);
    try expectEqual(@as(usize, 7), signed.secrets.len);
    try expectEqualStrings("ZIGAME_SIGN_PFX", signed.secrets[0]);
    try expectEqualStrings("ZIGAME_NOTARY_PASSWORD", signed.secrets[6]);
    const text = try fixture.session.project.readFile(allocator, workflow.relative_path, 1 << 20);
    defer allocator.free(text);
    for (signed.secrets) |name| {
        var needle: [64]u8 = undefined;
        try expect(std.mem.indexOf(u8, text, try std.fmt.bufPrint(&needle, "${{{{ secrets.{s} }}}}", .{name})) != null);
    }

    // Only the platforms that got a job; unsigned, none at all.
    const linux_only = try fixture.ops().writePublishWorkflow(allocator, .{ .targets = &.{"linux-x86_64"}, .sign = true });
    defer Session.freePublishWorkflow(allocator, linux_only);
    try expectEqual(@as(usize, 0), linux_only.secrets.len);
    const unsigned = try fixture.ops().writePublishWorkflow(allocator, .{});
    defer Session.freePublishWorkflow(allocator, unsigned);
    try expectEqual(@as(usize, 0), unsigned.secrets.len);
}

test "the engine as it ships pins no runtime, so the workflow is refused rather than written with jobs that cannot run" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    var pinned = try @import("../package/runtimes.zig").pinned(allocator);
    defer pinned.deinit();
    if (pinned.pinnedCount() > 0) return error.SkipZigTest;
    try expectError(error.NotSupported, fixture.ops().writePublishWorkflow(allocator, .{}));
    try expect(!fixture.session.project.exists(workflow.relative_path));
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(with_git: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "My Game", .{ .git = with_git });
        project.deinit();
        const session = try Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    /// Trimmed stdout of `git <args>` in the project. Caller frees.
    fn git(self: *Fixture, args: []const []const u8) ![]u8 {
        var argv: [8][]const u8 = undefined;
        argv[0] = "git";
        @memcpy(argv[1 .. args.len + 1], args);
        const result = try std.process.run(allocator, io, .{ .argv = argv[0 .. args.len + 1], .cwd = .{ .path = self.root } });
        defer allocator.free(result.stderr);
        errdefer allocator.free(result.stdout);
        if (!result.term.success()) return error.GitFailed;
        const trimmed = std.mem.trim(u8, result.stdout, " \r\n");
        std.mem.copyForwards(u8, result.stdout, trimmed);
        return allocator.realloc(result.stdout, trimmed.len);
    }

    /// `error.SkipZigTest` unless the project got its first commit (git
    /// installed, an identity configured).
    fn requireGit(self: *Fixture) !void {
        const head = self.git(&.{ "rev-parse", "HEAD" }) catch return error.SkipZigTest;
        allocator.free(head);
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};
