//! Bounds checks for lengths a FILE supplies, written so they hold at every
//! (A trial change for CI timing; this pull request is closed unmerged.)
//! `usize` width. The browser build is `wasm32`, where `usize` is 32 bits: a
//! check such as `pos + 12 + len > bytes.len` with `len` read from a hostile
//! PNG as `0xFFFFFFF4` wraps to a small number there, passes, and the slice
//! after it walks past the file (docs/TESTING.md -> "Fuzzing"). The same
//! question asked as a subtraction from what is left cannot wrap.
const std = @import("std");

/// Whether `length` bytes starting at `start` end inside `total` bytes —
/// `start + length <= total` — without ever computing `start + length`.
/// Generic over the size type so a native test can ask it at 32 bits.
pub fn fits(comptime Size: type, start: Size, length: Size, total: Size) bool {
    return start <= total and length <= total - start;
}

test {
    _ = @import("span_tests.zig");
}
