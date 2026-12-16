//! `authenticode.verify` against Windows itself: a file with no signature, a
//! file with a signature-shaped blob Windows cannot trust, and a real
//! embedded signature (Git for Windows' `git.exe`, signed by its maintainer —
//! the tests need git anyway) whose signer's names are read back. Elsewhere
//! the call answers `NotSupported` and the install checks a checksum.
const std = @import("std");
const builtin = @import("builtin");
const authenticode = @import("authenticode.zig");
const support = @import("signing_test_support.zig");
const program_path = @import("../util/program_path.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "an executable with no signature is unsigned, and a signature Windows cannot trust is untrusted" {
    if (builtin.os.tag != .windows) {
        try std.testing.expectError(error.NotSupported, authenticode.verify(allocator, "/bin/sh"));
        return;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const exe = try std.fs.path.join(allocator, &.{ buffer[0..length], "plain.exe" });
    defer allocator.free(exe);
    try support.writeMinimalPe(allocator, io, exe);
    try expectEqual(authenticode.Verdict.unsigned, try authenticode.verify(allocator, exe));

    // A script is not something Authenticode signs at all: unsigned too.
    const script = try std.fs.path.join(allocator, &.{ buffer[0..length], "butler.cmd" });
    defer allocator.free(script);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = script, .data = "@echo off\r\nexit /b 0\r\n" });
    try expectEqual(authenticode.Verdict.unsigned, try authenticode.verify(allocator, script));

    // The shape signtool leaves, with bytes no certificate ever signed.
    try support.appendAuthenticode(allocator, io, exe);
    switch (try authenticode.verify(allocator, exe)) {
        .untrusted => |code| try expect(code != 0),
        else => |verdict| {
            std.debug.print("a forged signature verified as {t}\n", .{verdict});
            return error.ForgedSignatureAccepted;
        },
    }
}

test "a real embedded signature is trusted and names its signer (git.exe, where Git for Windows installed it signed)" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const git = (try program_path.find(allocator, io, "git.exe")) orelse return error.SkipZigTest;
    defer allocator.free(git);
    switch (try authenticode.verify(allocator, git)) {
        .trusted => |signer| {
            try expect(signer.commonName().len > 0);
            // Whoever signed it, it is not itch corp.: the install compares
            // names, and this is the name it would compare.
            try expect(!std.mem.eql(u8, signer.commonName(), "itch corp."));
        },
        // A git built from source (scoop, a distro) carries no signature.
        .unsigned, .untrusted => return error.SkipZigTest,
    }
}

test "the untrusted codes read as words" {
    try expect(std.mem.indexOf(u8, authenticode.describe(authenticode.trust_e_bad_digest), "changed after") != null);
    try expect(std.mem.indexOf(u8, authenticode.describe(authenticode.cert_e_untrustedroot), "does not trust") != null);
    try expect(authenticode.describe(0x12345678).len > 0);
    const signer = authenticode.Signer.named("itch corp.", "itch corp.");
    try std.testing.expectEqualStrings("itch corp.", signer.commonName());
    try std.testing.expectEqualStrings("itch corp.", signer.organization());
}
