//! The per-user list of trusted folders (`trusted_projects.zig`,
//! docs/PRIVACY.md → "Trusting a project"): a folder is unknown until trusted,
//! trusted while it lists what it listed then, changed once it lists more —
//! and the list lives in a file of the test's own, never the person's.
const std = @import("std");
const builtin = @import("builtin");
const trusted_projects = @import("trusted_projects.zig");
const whole_file_testing = @import("../util/whole_file_testing.zig");

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;

const Scratch = struct {
    tmp: testing.TmpDir,
    file: []u8,

    fn init() !Scratch {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        return .{ .tmp = tmp, .file = try std.fs.path.join(allocator, &.{ buffer[0..length], "config", "trusted.json" }) };
    }

    fn deinit(self: *Scratch) void {
        allocator.free(self.file);
        self.tmp.cleanup();
    }
};

const digest_a: []const u8 = &@as([64]u8, @splat('a'));
const digest_b: []const u8 = &@as([64]u8, @splat('b'));

test "a folder is unknown until trusted, trusted with the same digest, and changed with another" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    const root = "D:\\games\\Cloned";
    try testing.expectEqual(trusted_projects.Standing.unknown, trusted_projects.standingIn(allocator, io, scratch.file, root, digest_a));
    try testing.expect(trusted_projects.remember(allocator, io, scratch.file, root, digest_a));
    try testing.expectEqual(trusted_projects.Standing.trusted, trusted_projects.standingIn(allocator, io, scratch.file, root, digest_a));
    // A hook added since: the digest differs, the card asks again.
    try testing.expectEqual(trusted_projects.Standing.changed, trusted_projects.standingIn(allocator, io, scratch.file, root, digest_b));
    // Trusting it again as it is now replaces the record, not adds one.
    try testing.expect(trusted_projects.remember(allocator, io, scratch.file, root, digest_b));
    var list = trusted_projects.loadFile(allocator, io, scratch.file);
    defer list.deinit();
    try testing.expectEqual(@as(usize, 1), list.items().len);
    try testing.expectEqualStrings(digest_b, list.items()[0].digest);
    try testing.expect(list.items()[0].trusted_at > 0);
}

test "trust persists in the file across a reload, and Remove forgets it" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try testing.expect(trusted_projects.remember(allocator, io, scratch.file, "/home/me/one", digest_a));
    try testing.expect(trusted_projects.remember(allocator, io, scratch.file, "/home/me/two", digest_b));
    {
        var reloaded = trusted_projects.loadFile(allocator, io, scratch.file);
        defer reloaded.deinit();
        try testing.expectEqual(@as(usize, 2), reloaded.items().len);
        // Newest first.
        try testing.expectEqualStrings("/home/me/two", reloaded.items()[0].path);
    }
    try testing.expect(try trusted_projects.forget(allocator, io, scratch.file, "/home/me/one"));
    try testing.expect(!try trusted_projects.forget(allocator, io, scratch.file, "/home/me/one"));
    try testing.expectEqual(trusted_projects.Standing.unknown, trusted_projects.standingIn(allocator, io, scratch.file, "/home/me/one", digest_a));
    try testing.expectEqual(trusted_projects.Standing.trusted, trusted_projects.standingIn(allocator, io, scratch.file, "/home/me/two", digest_b));
}

test "trusting a folder, or taking one back, keeps what another zigame trusts at that moment" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    const Trust = struct {
        file: []const u8,

        pub fn run(self: @This(), own: std.Io) !void {
            if (!trusted_projects.remember(std.heap.page_allocator, own, self.file, "/home/me/mine", digest_a)) return error.NotWritten;
        }
    };
    const TakeBack = struct {
        file: []const u8,

        pub fn run(self: @This(), own: std.Io) !void {
            if (!try trusted_projects.forget(std.heap.page_allocator, own, self.file, "/home/me/mine")) return error.NotWritten;
        }
    };
    var other = trusted_projects.List.init(allocator);
    defer other.deinit();
    try other.trustFolder("/home/me/theirs", digest_b, 7);
    const theirs = try other.encode(allocator);
    defer allocator.free(theirs);
    try whole_file_testing.whileAnotherWrites(io, scratch.file, theirs, Trust{ .file = scratch.file });
    try testing.expectEqual(trusted_projects.Standing.trusted, trusted_projects.standingIn(allocator, io, scratch.file, "/home/me/theirs", digest_b));
    try testing.expectEqual(trusted_projects.Standing.trusted, trusted_projects.standingIn(allocator, io, scratch.file, "/home/me/mine", digest_a));

    try other.trustFolder("/home/me/mine", digest_a, 8);
    try other.trustFolder("/home/me/later", digest_b, 9);
    const later = try other.encode(allocator);
    defer allocator.free(later);
    try whole_file_testing.whileAnotherWrites(io, scratch.file, later, TakeBack{ .file = scratch.file });
    try testing.expectEqual(trusted_projects.Standing.trusted, trusted_projects.standingIn(allocator, io, scratch.file, "/home/me/later", digest_b));
    try testing.expectEqual(trusted_projects.Standing.unknown, trusted_projects.standingIn(allocator, io, scratch.file, "/home/me/mine", digest_a));
}

test "a Windows folder is the same folder in either case and either separator" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var list = trusted_projects.List.init(allocator);
    defer list.deinit();
    try list.trustFolder("D:\\Games\\Cloned", digest_a, 1);
    try testing.expectEqual(trusted_projects.Standing.trusted, list.standing("d:/games/cloned/", digest_a));
}

test "a corrupt or missing list trusts nothing, and no list at all means every folder asks" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    try testing.expectEqual(trusted_projects.Standing.unknown, trusted_projects.standingIn(allocator, io, scratch.file, "/x", digest_a));
    try scratch.tmp.dir.createDirPath(io, "config");
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "config/trusted.json", .data = "{\"projects\": [ {\"path\": " });
    try testing.expectEqual(trusted_projects.Standing.unknown, trusted_projects.standingIn(allocator, io, scratch.file, "/x", digest_a));
    // A record with no digest could match any project: it is not read.
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "config/trusted.json", .data = "{\"projects\":[{\"path\":\"/x\"}]}" });
    try testing.expectEqual(trusted_projects.Standing.unknown, trusted_projects.standingIn(allocator, io, scratch.file, "/x", ""));
    try testing.expectEqual(trusted_projects.Standing.unknown, trusted_projects.standingIn(allocator, io, null, "/x", digest_a));
    try testing.expect(!trusted_projects.remember(allocator, io, null, "/x", digest_a));
}

test "a test build never reads or writes the person's own trusted list" {
    // Without the override variable a test build has no list to touch, so no
    // test that creates a project (and trusts it) can change the real file.
    var environ = @import("user_paths.zig").readEnv(allocator) orelse return;
    defer environ.deinit();
    if (environ.get(trusted_projects.override_variable) != null) return error.SkipZigTest;
    try testing.expectEqual(@as(?[]u8, null), trusted_projects.filePath(allocator));
}

test "a new project below somebody else's hooks is not trusted with them unseen" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    // A clone, and in it a project that got no repository of its own (no Git).
    for ([_][]const u8{ "clone/.git", "clone/.agents", "clone/game" }) |folder| try scratch.tmp.dir.createDirPath(io, folder);
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "clone/.git/HEAD", .data = "" });
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "clone/.agents/hooks.json", .data = "{\"on\":{}}" });
    const root = try scratch.tmp.dir.realPathFileAlloc(io, "clone/game", allocator);
    defer allocator.free(root);
    trusted_projects.trustNewProjectIn(allocator, io, scratch.file, root);
    var list = trusted_projects.loadFile(allocator, io, scratch.file);
    defer list.deinit();
    try testing.expectEqual(@as(usize, 0), list.items().len);
}
