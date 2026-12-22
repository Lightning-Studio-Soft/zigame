//! Tests for cutting a text between two letters (`util/letters.zig`).
const std = @import("std");
const letters = @import("letters.zig");

const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

test "letters: a text ends with its last whole letter wherever it is cut, and loses no other" {
    // Two bytes a letter, three, three, four, and a mix of them.
    for ([_][]const u8{ "Привет, мир", "สวัสดีชาวโลก", "こんにちは、世界", "😀🎮🚗", "a1é日😀", "plain", "" }) |line| {
        for (0..line.len + 3) |room| {
            errdefer std.debug.print("\"{s}\" in {d} bytes\n", .{ line, room });
            const kept = letters.whole(line, room);
            try expect(kept.len <= room and std.unicode.utf8ValidateSlice(kept));
            try expect(std.mem.startsWith(u8, line, kept));
            const next = std.unicode.utf8ByteSequenceLength(if (kept.len < line.len) line[kept.len] else 'x') catch unreachable;
            try expect(kept.len == line.len or kept.len + next > room);
        }
    }
}

test "letters: a text cut before it came loses the rest of its last letter, and only that" {
    for ([_][]const u8{ "Дом", "ไทย", "日本", "😀" }) |line| {
        const last = std.unicode.utf8ByteSequenceLength(line[0]) catch unreachable;
        for (1..last) |missing| {
            const kept = letters.whole(line[0 .. line.len - missing], 100);
            try expectEqualStrings(line[0 .. line.len - last], kept);
        }
    }
    // What was never a letter is nobody's cut.
    for ([_][]const u8{ "a\xff", "\x80\x80\x80\x80\x80", "\x80" }) |bytes| try expectEqualStrings(bytes, letters.whole(bytes, 100));
}
