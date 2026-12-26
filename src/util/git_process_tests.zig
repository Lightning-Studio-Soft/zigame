//! `git_process`: a test's `git` reads none of the person's own settings, and is looked for
//! only where the test says.
const std = @import("std");
const builtin = @import("builtin");
const git_process = @import("git_process.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;

test "a test build's git reads no global config, whatever the person's ~/.gitconfig says" {
    // Windows' test git already runs without HOME (`git_process.isolate_global_config`).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    _ = git_process.gitExecutable(io) catch return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    // Isolated, the global file is `/dev/null`: an empty list, exit 0. A real
    // one lists the person's settings; none at all is "unable to read", 128.
    const result = try git_process.run(allocator, io, root, &.{ "git", "config", "--global", "--list" });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expect(result.term.success());
    try std.testing.expectEqualStrings("", result.stdout);
}

test "a test build's git reads no system config either: Xcode's sets init.defaultBranch = main" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    _ = git_process.gitExecutable(io) catch return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const made = try git_process.run(allocator, io, root, &.{ "git", "init", "-q" });
    allocator.free(made.stdout);
    allocator.free(made.stderr);
    try std.testing.expect(made.term.success());
    // Every setting git sees is the new repository's own, but the one that it is given each time.
    const listed = try git_process.run(allocator, io, root, &.{ "git", "config", "--list", "--show-scope" });
    defer allocator.free(listed.stdout);
    defer allocator.free(listed.stderr);
    try std.testing.expect(listed.term.success());
    var lines = std.mem.tokenizeScalar(u8, listed.stdout, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "local\t") and !std.ascii.eqlIgnoreCase(line, "command\tlog.showSignature=false")) {
            std.debug.print("a setting from outside the repository: {s}\n", .{line});
            return error.TestUnexpectedResult;
        }
    }
    // And the branch it made is git's own default, not anyone's choice.
    const head = try git_process.run(allocator, io, root, &.{ "git", "symbolic-ref", "--short", "HEAD" });
    defer allocator.free(head.stdout);
    defer allocator.free(head.stderr);
    try std.testing.expectEqualStrings("master", std.mem.trim(u8, head.stdout, " \r\n"));
}

test "whoever names a PATH to look for Git on is told of no other Git of this computer" {
    var environ: std.process.Environ.Map = .init(allocator);
    defer environ.deinit();
    try environ.put("ProgramFiles", "C:\\Program Files");
    try environ.put("LOCALAPPDATA", "C:\\local");
    const cases = [_]struct { where: git_process.Where, folders: [2]?[]const u8 }{
        .{ .where = .{}, .folders = .{ "C:\\Program Files", "C:\\local" } },
        .{ .where = .{ .path = "" }, .folders = .{ null, null } },
        .{ .where = .{ .path = "C:\\bin" }, .folders = .{ null, null } },
        .{ .where = .{ .path = "", .local_app_data = "D:\\a" }, .folders = .{ null, "D:\\a" } },
        .{ .where = .{ .local_app_data = "D:\\a" }, .folders = .{ "C:\\Program Files", "D:\\a" } },
    };
    for (cases) |case| {
        errdefer std.debug.print("PATH: {?s}\n", .{case.where.path});
        try std.testing.expectEqualDeep(case.folders, case.where.installFolders(&environ));
    }
}

test "git answers what it is asked for, also where a person has it say who signed each commit" {
    _ = git_process.gitExecutable(io) catch return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    // Stands in for GnuPG, which git asks about the signature.
    try tmp.dir.writeFile(io, .{ .sub_path = "gpg.sh", .data = "#!/bin/sh\necho 'gpg: Signature made just now' >&2\necho '[GNUPG:] GOODSIG 0123456789ABCDEF Tester'\n" });
    if (builtin.os.tag != .windows) {
        const program = try tmp.dir.openFile(io, "gpg.sh", .{});
        defer program.close(io);
        try program.setPermissions(io, .fromMode(0o755));
    }
    try tmp.dir.writeFile(io, .{
        .sub_path = "signed",
        // The tree is the empty one.
        .data = "tree 4b825dc642cb6eb9a060e54bf8d69288fbee4904\n" ++
            "author Tester <tester@example.invalid> 1500000000 +0000\ncommitter Tester <tester@example.invalid> 1500000000 +0000\n" ++
            "gpgsig -----BEGIN PGP SIGNATURE-----\n \n bWFkZSB1cA==\n -----END PGP SIGNATURE-----\n\na hill\n",
    });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const program_path = try std.fmt.bufPrint(&path_buffer, "{s}/gpg.sh", .{root});
    std.mem.replaceScalar(u8, program_path, '\\', '/');
    const signed = "47c8bfad483609c08b86ebcdff0100ad4766351a";
    for ([_][]const []const u8{
        &.{ "git", "init", "-q" },
        &.{ "git", "config", "gpg.program", program_path },
        &.{ "git", "config", "log.showSignature", "true" },
        &.{ "git", "hash-object", "-t", "commit", "-w", "signed" },
        &.{ "git", "log", "-1", "--format=%s", signed },
    }, [_][]const u8{ "", "", "", signed ++ "\n", "a hill\n" }) |argv, answer| {
        const result = try git_process.run(allocator, io, root, argv);
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        errdefer std.debug.print("git {s}: {s}\n", .{ argv[1], result.stderr });
        try std.testing.expect(result.term.success());
        try std.testing.expectEqualStrings(answer, result.stdout);
    }
}
