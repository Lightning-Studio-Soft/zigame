//! Paths in the chat (`chat_links.zig`): a tool's absolute path and a reply's
//! word become one project-relative form, and nothing outside the project
//! ever does.
const std = @import("std");
const builtin = @import("builtin");
const chat_links = @import("chat_links.zig");

const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

fn relative(root: []const u8, path: []const u8) ?[]const u8 {
    const Static = struct {
        var buffer: [chat_links.max_path_bytes]u8 = undefined;
    };
    return chat_links.projectRelative(&Static.buffer, root, path);
}

test "an absolute path under the root becomes project-relative with forward slashes" {
    try expectEqualStrings("DESIGN.md", relative("D:\\Games\\fox", "D:\\Games\\fox\\DESIGN.md").?);
    try expectEqualStrings("scripts/fox.lua", relative("D:\\Games\\fox", "D:\\Games\\fox\\scripts\\fox.lua").?);
    try expectEqualStrings("scripts/fox.lua", relative("D:\\Games\\fox", "D:/Games/fox/scripts/fox.lua").?);
    try expectEqualStrings("art/fox.png", relative("/home/me/fox", "/home/me/fox/art/./fox.png").?);
    // A root written with a trailing separator is the same root.
    try expectEqualStrings("a.md", relative("/home/me/fox/", "/home/me/fox/a.md").?);
}

test "a relative path is kept, cleaned of dots" {
    try expectEqualStrings("DESIGN.md", relative("D:\\Games\\fox", "DESIGN.md").?);
    try expectEqualStrings("scripts/fox.lua", relative("D:\\Games\\fox", "./scripts\\fox.lua").?);
}

test "a file's address is the path it leads to, without the lines it points at" {
    try expectEqualStrings("scripts/fox.lua", relative("/home/me/fox", "file:///home/me/fox/scripts/fox.lua").?);
    try expectEqualStrings("scripts/fox.lua", relative("/home/me/fox", "file:///home/me/fox/scripts/fox.lua#L10-L20").?);
    try expectEqualStrings("art/red #1.png", relative("/home/me/my fox", "FILE://localhost/home/me/my%20fox/art/red%20%231.png").?);
    try expectEqualStrings("scripts/fox.lua", relative("D:\\Games\\fox", "file:///D:/Games/fox/scripts/fox.lua").?);
    const letters: [5000]u8 = @splat('a');
    var long_buffer: [5100]u8 = undefined;
    for ([_][]const u8{
        "file:///etc/passwd",
        "file:///home/me/fox/%2e%2e/secret.md",
        "file:///home/me/fox",
        // Another computer's, and a page.
        "file://server/home/me/fox/DESIGN.md",
        "https://example.com/home/me/fox/DESIGN.md",
        "file://",
        try std.fmt.bufPrint(&long_buffer, "file:///home/me/fox/{s}", .{&letters}),
    }) |address| {
        errdefer std.debug.print("a link: {s}\n", .{address});
        try expect(relative("/home/me/fox", address) == null);
    }
}

test "a path outside the project is never a link" {
    try expect(relative("D:\\Games\\fox", "D:\\Games\\other\\DESIGN.md") == null);
    // A sibling whose name starts with the root's is outside it too.
    try expect(relative("D:\\Games\\fox", "D:\\Games\\foxes\\DESIGN.md") == null);
    try expect(relative("D:\\Games\\fox", "D:\\Games\\fox\\..\\secret.md") == null);
    try expect(relative("D:\\Games\\fox", "../secret.md") == null);
    try expect(relative("D:\\Games\\fox", "scripts/../../secret.md") == null);
    try expect(relative("D:\\Games\\fox", "C:\\Windows\\win.ini") == null);
    try expect(relative("D:\\Games\\fox", "C:secret.md") == null);
    try expect(relative("D:\\Games\\fox", "D:\\Games\\fox") == null);
    try expect(relative("D:\\Games\\fox", "") == null);
    try expect(relative("/home/me/fox", "/etc/passwd") == null);
}

test "Windows compares a root without case, other systems with it" {
    const found = relative("D:\\Games\\Fox", "d:\\games\\fox\\DESIGN.md");
    if (builtin.os.tag == .windows) {
        try expectEqualStrings("DESIGN.md", found.?);
    } else {
        try expect(found == null);
    }
}

test "a path longer than the buffer is no link rather than a cut one" {
    var small: [8]u8 = undefined;
    try expect(chat_links.projectRelative(&small, "/fox", "/fox/scripts/fox.lua") == null);
    try expectEqualStrings("a/b.lua", chat_links.projectRelative(&small, "/fox", "/fox/a/b.lua").?);
}

test "the folder of a project-relative path" {
    try expectEqualStrings("docs/art", chat_links.folderOf("docs/art/plan.md"));
    try expectEqualStrings("", chat_links.folderOf("DESIGN.md"));
}

test "the cache forgets its answers when the revision moves" {
    var cache: chat_links.Cache = .{};
    cache.follow(3);
    try expect(cache.count == 0);
    cache.count = 5;
    cache.follow(3);
    try expect(cache.count == 5);
    cache.follow(4);
    try expect(cache.count == 0);
}

test "adversarial-gpu: chat_links.Cache remembers more than 64 distinct words per revision" {
    const Project = @import("../project/project.zig").Project;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buf);
    const root = try std.fs.path.join(std.testing.allocator, &.{ buf[0..len], "proj" });
    defer std.testing.allocator.free(root);
    var project = try Project.createWithOptions(std.testing.allocator, root, "empty", "Links", .{ .git = false });
    defer project.deinit();
    try project.writeFile("doc_100.md", "# hi\n");

    var cache: chat_links.Cache = .{};
    cache.follow(1);
    const links: chat_links.Links = .{ .project = &project, .cache = &cache };
    const filter = links.filter();
    var index: usize = 0;
    while (index < 100) : (index += 1) {
        var word_buf: [32]u8 = undefined;
        const word = std.fmt.bufPrint(&word_buf, "missing_{d}.md", .{index}) catch unreachable;
        try expect(!filter.accepts(filter.context, word));
    }
    try expect(filter.accepts(filter.context, "doc_100.md"));
    // Delete the file on disk: within the same revision the cached answer must
    // still be returned without re-statting disk.
    const full = try project.resolve(std.testing.allocator, "doc_100.md");
    defer std.testing.allocator.free(full);
    try std.Io.Dir.cwd().deleteFile(std.testing.io, full);
    try expect(filter.accepts(filter.context, "doc_100.md"));
    // Next revision forgets the cache and sees the deletion.
    cache.follow(2);
    try expect(!filter.accepts(filter.context, "doc_100.md"));
}
