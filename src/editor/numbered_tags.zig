//! **Tags for the rows of a list**: `prefix0`, `prefix1`, and so on. A dvui
//! tag must be unique in a frame and outlive it, so they are made when zigame
//! is compiled. The digits are put on by hand: `std.fmt` at compile time costs
//! the compiler about 160 steps a tag, this about four.

/// `prefix` and the number of each of `count` rows, from 0.
pub fn numbered(comptime prefix: []const u8, comptime count: usize) [count][]const u8 {
    return numberedWith(prefix, "", count);
}

/// The same with `suffix` behind the number.
pub fn numberedWith(comptime prefix: []const u8, comptime suffix: []const u8, comptime count: usize) [count][]const u8 {
    comptime {
        @setEvalBranchQuota(1000 + 20 * count);
        var tags: [count][]const u8 = undefined;
        for (&tags, 0..) |*tag, number| tag.* = prefix ++ digits(number) ++ suffix;
        return tags;
    }
}

/// `number` written out.
pub fn digits(comptime number: usize) []const u8 {
    const last = "0123456789"[number % 10 ..][0..1];
    return if (number < 10) last else comptime digits(number / 10) ++ last;
}

test {
    _ = @import("numbered_tags_tests.zig");
}
