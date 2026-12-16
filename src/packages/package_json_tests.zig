const std = @import("std");
const package_json = @import("package_json.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn refusal(bytes: []const u8) !?package_json.Problem {
    var result = try package_json.parse(std.testing.allocator, bytes);
    switch (result) {
        .ok => |*parsed| {
            parsed.deinit();
            return null;
        },
        .refused => |problem| return problem,
    }
}

test "a package.json names the package, its version and one line about it" {
    var result = try package_json.parse(std.testing.allocator,
        \\{ "name": "platformer-kit", "version": "1.2.0-beta.1", "description": "Coins and a camera.", "later": {"keys": "ignored"} }
    );
    switch (result) {
        .ok => |*parsed| {
            defer parsed.deinit();
            try expectEqualStrings("platformer-kit", parsed.info.name);
            try expectEqualStrings("1.2.0-beta.1", parsed.info.version);
            try expectEqualStrings("Coins and a camera.", parsed.info.description);
        },
        .refused => return error.Refused,
    }
}

test "a package.json that cannot name a folder, a version or one line is refused with the reason" {
    try expectEqual(package_json.Problem.not_json, (try refusal("{name")).?);
    try expectEqual(package_json.Problem.not_an_object, (try refusal("[1,2]")).?);
    try expectEqual(package_json.Problem.missing_name, (try refusal("{\"version\":\"1\",\"description\":\"\"}")).?);
    try expectEqual(package_json.Problem.invalid_name, (try refusal("{\"name\":\"Kit\",\"version\":\"1\",\"description\":\"\"}")).?);
    try expectEqual(package_json.Problem.invalid_name, (try refusal("{\"name\":\"../up\",\"version\":\"1\",\"description\":\"\"}")).?);
    try expectEqual(package_json.Problem.invalid_name, (try refusal("{\"name\":\"-kit\",\"version\":\"1\",\"description\":\"\"}")).?);
    try expectEqual(package_json.Problem.missing_version, (try refusal("{\"name\":\"kit\",\"description\":\"\"}")).?);
    try expectEqual(package_json.Problem.invalid_version, (try refusal("{\"name\":\"kit\",\"version\":\"one\",\"description\":\"\"}")).?);
    try expectEqual(package_json.Problem.invalid_version, (try refusal("{\"name\":\"kit\",\"version\":\"\",\"description\":\"\"}")).?);
    try expectEqual(package_json.Problem.missing_description, (try refusal("{\"name\":\"kit\",\"version\":\"1\"}")).?);
    try expectEqual(package_json.Problem.invalid_description, (try refusal("{\"name\":\"kit\",\"version\":\"1\",\"description\":\"two\\nlines\"}")).?);
    try expect(package_json.Problem.invalid_name.words().len > 20);
}

test "names are lower-case path segments of at most 48 bytes" {
    try expect(package_json.validName("kit"));
    try expect(package_json.validName("2d_kit-v2"));
    try expect(!package_json.validName(""));
    try expect(!package_json.validName("Kit"));
    try expect(!package_json.validName("a/b"));
    try expect(!package_json.validName("a.b"));
    try expect(!package_json.validName("_kit"));
    const longest = "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuv";
    try expectEqual(@as(usize, 48), longest.len);
    try expect(package_json.validName(longest));
    try expect(!package_json.validName(longest ++ "w"));
}

test "render writes what parse reads back" {
    const text = try package_json.render(std.testing.allocator, .{ .name = "kit", .version = "1.0.0", .description = "A kit." });
    defer std.testing.allocator.free(text);
    var result = try package_json.parse(std.testing.allocator, text);
    switch (result) {
        .ok => |*parsed| {
            defer parsed.deinit();
            try expectEqualStrings("kit", parsed.info.name);
        },
        .refused => return error.Refused,
    }
}
