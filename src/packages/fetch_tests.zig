//! The fetch against a local bare repository (never the network): the default
//! branch, a branch, a tag, a short commit id, a revision that is not there,
//! and the two arguments git must never read as options.
const std = @import("std");
const fetch = @import("fetch.zig");
const test_repo = @import("test_repo.zig");

const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;
const io = std.testing.io;

fn scratch(repo: *test_repo.Repo, name: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ repo.root, name });
}

fn readIn(dir: []const u8, rel: []const u8) ![]u8 {
    const path = try std.fs.path.join(allocator, &.{ dir, rel });
    defer allocator.free(path);
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20));
}

test "a fetch checks out the default branch, a branch, a tag or a short commit id, and names the commit" {
    var repo = try test_repo.Repo.init(allocator, io);
    defer repo.deinit();
    const first = try repo.commit(&.{.{ .path = "scripts/a.lua", .contents = "return 1\r\n" }}, &.{}, "main");
    try repo.tag("v1");
    const second = try repo.commit(&.{.{ .path = "scripts/a.lua", .contents = "return 2\n" }}, &.{}, "main");
    const side = try repo.commit(&.{.{ .path = "scripts/a.lua", .contents = "return 3\n" }}, &.{}, "side");

    var failure: fetch.Failure = .{};
    const head_dir = try scratch(&repo, "head");
    defer allocator.free(head_dir);
    const head = try fetch.fetch(allocator, io, head_dir, repo.bare, null, &failure);
    // `side` was pushed last, but it is not the default branch.
    try expectEqualStrings(&second, &head.commit);
    const text = try readIn(head_dir, "scripts/a.lua");
    defer allocator.free(text);
    try expectEqualStrings("return 2\n", text);

    const branch_dir = try scratch(&repo, "branch");
    defer allocator.free(branch_dir);
    try expectEqualStrings(&side, &(try fetch.fetch(allocator, io, branch_dir, repo.bare, "side", &failure)).commit);

    const tag_dir = try scratch(&repo, "tag");
    defer allocator.free(tag_dir);
    try expectEqualStrings(&first, &(try fetch.fetch(allocator, io, tag_dir, repo.bare, "v1", &failure)).commit);
    // The commit's bytes, exactly: no line-ending conversion on the way out.
    const crlf = try readIn(tag_dir, "scripts/a.lua");
    defer allocator.free(crlf);
    try expectEqualStrings("return 1\r\n", crlf);

    const short_dir = try scratch(&repo, "short");
    defer allocator.free(short_dir);
    try expectEqualStrings(&first, &(try fetch.fetch(allocator, io, short_dir, repo.bare, first[0..9], &failure)).commit);
}

test "a revision or a repository that is not there fails with git's own words" {
    var repo = try test_repo.Repo.init(allocator, io);
    defer repo.deinit();
    _ = try repo.commit(&.{.{ .path = "package.json", .contents = "{}" }}, &.{}, "main");
    var failure: fetch.Failure = .{};
    const missing_rev = try scratch(&repo, "missing-rev");
    defer allocator.free(missing_rev);
    try std.testing.expectError(error.FetchFailed, fetch.fetch(allocator, io, missing_rev, repo.bare, "no-such-branch", &failure));
    try expectEqualStrings("no branch, tag or commit called \"no-such-branch\" in that repository", failure.message());

    const missing_repo = try scratch(&repo, "missing-repo");
    defer allocator.free(missing_repo);
    const nowhere = try std.fs.path.join(allocator, &.{ repo.root, "nothing-here.git" });
    defer allocator.free(nowhere);
    failure = .{};
    try std.testing.expectError(error.FetchFailed, fetch.fetch(allocator, io, missing_repo, nowhere, null, &failure));
    // The reason, not the advice git prints after it.
    try expect(std.mem.indexOf(u8, failure.message(), "nothing-here.git") != null);
    try expect(!std.mem.startsWith(u8, failure.message(), "fatal:"));
}

test "a URL or a revision that git would read as an option is refused before git runs" {
    var failure: fetch.Failure = .{};
    try std.testing.expectError(error.InvalidReference, fetch.fetch(allocator, io, "unused", "--upload-pack=touch pwned", null, &failure));
    try std.testing.expectError(error.InvalidReference, fetch.fetch(allocator, io, "unused", "https://example.com/x.git", "--output=pwned", &failure));
}
