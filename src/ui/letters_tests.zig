//! Words compared the way a person reads them: `src/ui/letters.zig`.
const std = @import("std");
const testing = std.testing;
const letters = @import("letters.zig");

test "a search finds a word whatever its case and accents" {
    try testing.expect(letters.contains("Épée du Roi", "epee"));
    try testing.expect(letters.contains("Epee du Roi", "ÉPÉE"));
    try testing.expect(letters.contains("Épée du Roi", "e d"));
    try testing.expect(letters.contains("aaab", "aab"));
    try testing.expect(letters.contains("Меч", "меч"));
    try testing.expect(letters.contains("ΣΠΑΘΊ", "σπαθί"));
    try testing.expect(letters.contains("anything", ""));
    try testing.expect(!letters.contains("Epee", "epees"));
    try testing.expect(!letters.contains("", "a"));
}

test "names sort by letter, accents and capitals beside their plain letter" {
    try testing.expectEqual(std.math.Order.lt, letters.order("Épée", "Fauchon"));
    try testing.expectEqual(std.math.Order.lt, letters.order("axe", "Bow"));
    try testing.expectEqual(std.math.Order.lt, letters.order("Bow", "bowl"));
    try testing.expectEqual(std.math.Order.gt, letters.order("bow", "Bow"));
    try testing.expectEqual(std.math.Order.eq, letters.order("bow", "bow"));
    try testing.expect(letters.same("ÉPÉE", "epee"));
    try testing.expect(!letters.same("epee", "epe"));
}

test "letters made ready to be sorted never contradict the whole comparison" {
    var random = std.Random.DefaultPrng.init(11);
    const alphabet = [_][]const u8{ "a", "É", "e", "Z", "я", "字", "🗡", " ", "\xFF", "" };
    var first: [40]u8 = undefined;
    var second: [40]u8 = undefined;
    // Room for them all, and too little for some.
    for ([_]usize{ 80, 7 }) |room| for (0..4000) |_| {
        const texts = [2][]const u8{ spell(random.random(), &alphabet, &first), spell(random.random(), &alphabet, &second) };
        var buffers: [2][80]u8 = undefined;
        const one = letters.folded(texts[0], buffers[0][0..room]);
        const other = letters.folded(texts[1], buffers[1][0..room]);
        const shared = @min(one.len, other.len);
        const quick = std.mem.order(u8, one[0..shared], other[0..shared]);
        const whole = letters.order(texts[0], texts[1]);
        if (quick != .eq) {
            try testing.expectEqual(whole, quick);
        } else if (room == 80) {
            try testing.expectEqual(one.len == other.len, letters.same(texts[0], texts[1]));
            if (one.len != other.len) try testing.expectEqual(whole, std.math.order(one.len, other.len));
        }
    };
}

fn spell(random: std.Random, alphabet: []const []const u8, buffer: []u8) []const u8 {
    var length: usize = 0;
    for (0..random.uintLessThan(usize, 8)) |_| {
        const letter = alphabet[random.uintLessThan(usize, alphabet.len)];
        @memcpy(buffer[length..][0..letter.len], letter);
        length += letter.len;
    }
    return buffer[0..length];
}

test "bytes that are no text are compared as they are" {
    try testing.expect(letters.contains("a\xFFb", "\xFF"));
    try testing.expectEqual(std.math.Order.eq, letters.order("\xC3", "\xC3"));
    try testing.expect(!letters.same("\xC3", "\xC4"));
    var random = std.Random.DefaultPrng.init(7);
    var bytes: [24]u8 = undefined;
    for (0..500) |_| {
        random.fill(&bytes);
        _ = letters.order(bytes[0..12], bytes[12..]);
        try testing.expect(letters.contains(&bytes, bytes[0..0]));
        try testing.expect(letters.same(&bytes, &bytes));
    }
}
