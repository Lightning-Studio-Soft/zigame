//! **How deep a call goes into its stack**, as a number: the stack below the
//! caller is painted, the call runs, and the lowest word it wrote over says
//! what it took. In a Debug build every value that is handed on by value has a
//! place of its own in each function it passes through, so a big struct made
//! in one function and returned through three more takes its size many times
//! over. The first thread of a program has 8 MB on Linux and on a Mac, and
//! what else is on it depends on which test of the process came first: such an
//! overflow comes by chance and takes the whole test program with it, where a
//! number fails one test by name (docs/TESTING.md → "The stack a call takes").
//!
//! ```
//! const bytes = try stack_depth.of(4 * 1024 * 1024, session, struct {
//!     fn open(live: *Session) !void { ... }
//! }.open);
//! ```
const std = @import("std");

/// The bytes of the stack that `work(context)` wrote into, from the caller
/// down; `room` when it was that much or more. The caller's stack has to have
/// `room` left.
pub fn of(comptime room: usize, context: anytype, comptime work: anytype) !usize {
    const lowest = paint(room);
    const result = @call(.never_inline, work, .{context});
    const depth = written(room, lowest);
    try result;
    return depth;
}

/// No value that code writes by habit: not zero, not a small number, not the
/// 0xaa of an undefined one.
const paint_word: u64 = 0x5c3a_96e1_5c3a_96e1;

/// Fills the `room` bytes below its caller and answers where they begin.
noinline fn paint(comptime room: usize) usize {
    var area: [room / @sizeOf(u64)]u64 = undefined;
    const words: [*]volatile u64 = &area;
    // From the top down, as Windows hands a stack out: page by page.
    var index: usize = area.len;
    while (index > 0) {
        index -= 1;
        words[index] = paint_word;
    }
    return @intFromPtr(&area);
}

noinline fn written(comptime room: usize, lowest: usize) usize {
    const words: [*]const volatile u64 = @ptrFromInt(lowest);
    for (0..room / @sizeOf(u64)) |index| {
        if (words[index] != paint_word) return room - index * @sizeOf(u64);
    }
    return 0;
}

test {
    _ = @import("stack_depth_tests.zig");
}
