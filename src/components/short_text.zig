//! A name or a path in a component: a fixed array with its length beside it.

/// Copy `text` into `buffer` and return its length. What does not fit is cut,
/// one zero always stays behind it, and nothing older is left in the rest.
pub fn store(buffer: []u8, text: []const u8) u8 {
    const length = @min(text.len, buffer.len - 1);
    @memcpy(buffer[0..length], text[0..length]);
    @memset(buffer[length..], 0);
    return @intCast(length);
}
