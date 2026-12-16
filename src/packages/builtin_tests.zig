//! The packages this engine carries hold themselves to the rules any package
//! is held to: a `package.json` naming the package, a url the entries accept,
//! and every script's knobs declared as fields that read without an error.
const std = @import("std");
const builtin_packages = @import("builtin.zig");
const package_json = @import("package_json.zig");
const entries = @import("entries.zig");
const content_hash = @import("content_hash.zig");
const test_support = @import("../scripting/test_support.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

test "every carried package has a package.json that names it and an entry that validates" {
    try expect(builtin_packages.all.len >= 2);
    for (&builtin_packages.all) |*package| {
        var saw_manifest = false;
        for (package.files) |file| {
            try expect(file.path.len > 0 and file.path[0] != '/');
            try expect(std.mem.indexOfScalar(u8, file.path, '\\') == null);
            if (!std.mem.eql(u8, file.path, package_json.file_name)) continue;
            saw_manifest = true;
            var result = try package_json.parse(allocator, file.contents);
            switch (result) {
                .ok => |*parsed| {
                    defer parsed.deinit();
                    try expectEqualStrings(package.name, parsed.info.name);
                },
                .refused => |problem| {
                    std.debug.print("{s}: {s}\n", .{ package.name, problem.words() });
                    return error.Refused;
                },
            }
        }
        try expect(saw_manifest);
        var hash: content_hash.Hash = undefined;
        const entry = try builtin_packages.entryOf(allocator, package, &hash);
        try expect(entries.validate(entry) == null);
        try expect(entry.isBuiltin());
        try expectEqual(package, builtin_packages.fromUrl(entry.url).?);
    }
    try expect(builtin_packages.find("coins") != null);
    try expect(builtin_packages.find("pickups") != null);
    try expect(builtin_packages.find("nope") == null);
    try expect(builtin_packages.fromUrl("https://example.com/coins") == null);
}

test "every carried script declares its knobs as fields that read without a problem" {
    var harness: test_support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var scripts: usize = 0;
    for (&builtin_packages.all) |*package| {
        for (package.files) |file| {
            if (!std.mem.endsWith(u8, file.path, ".lua")) continue;
            var rel_buffer: [256]u8 = undefined;
            const rel = try std.fmt.bufPrint(&rel_buffer, "packages/{s}/{s}", .{ package.name, file.path });
            if (std.fs.path.dirname(rel)) |parent| try harness.tmp.dir.createDirPath(std.testing.io, parent);
            try harness.write(rel, file.contents);
            const declaration = harness.runtime.fields.get(rel) orelse {
                std.debug.print("{s} declares no fields: a package's knobs are fields, so tuning it never edits it\n", .{rel});
                return error.NoFields;
            };
            if (declaration.problem.len > 0) {
                std.debug.print("{s}: {s}\n", .{ rel, declaration.problem });
                return error.BadDeclaration;
            }
            try expect(declaration.descriptors.len > 0);
            scripts += 1;
        }
    }
    try expectEqual(@as(usize, 5), scripts);
}
