//! **What zigame can do, in a terminal**: `zigame features [words]` answers a
//! person who has no agent at hand (`knowhow/help.zig`, the chat's `/help`), and
//! `zigame docs features` writes the same list as a page (`docs/FEATURES.md`).
//! No project and no session: it is about zigame and this computer.
const std = @import("std");
const about = @import("../knowhow/about.zig");
const args_mod = @import("args.zig");
const facts = @import("../project/facts.zig");
const features = @import("../project/features.zig");
const features_page = @import("../project/features_page.zig");
const help = @import("../knowhow/help.zig");
const ThisComputer = @import("../ops/this_computer.zig");

const Allocator = std.mem.Allocator;
const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;

/// `zigame features [words]`.
pub fn run(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const computer: ThisComputer = .{ .allocator = init.gpa, .io = init.io };
    try answer(init.gpa, invocation.rest(), computer.here(), out);
    return 0;
}

/// What `asked`, the words after the command, find; everything when there are
/// none.
pub fn answer(allocator: Allocator, asked: []const []const u8, here: about.Here, out: *Writer) !void {
    if (asked.len == 0) {
        try out.writeAll("What zigame can do. A word or a question finds one thing: zigame features trailer\n\n");
        return help.writeAll(out);
    }
    const question = try std.mem.join(allocator, " ", asked);
    defer allocator.free(question);
    const text = try help.answer(allocator, .terminal, question, here);
    defer allocator.free(text);
    try out.writeAll(text);
}

/// `zigame docs features [--out <file>]`: the page, printed or written whole.
pub fn writePage(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    var page: Writer.Allocating = .init(init.gpa);
    defer page.deinit();
    try features_page.write(&page.writer);
    const path = invocation.out orelse {
        try out.writeAll(page.written());
        return 0;
    };
    std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = page.written() }) catch |err| {
        try out.print("zigame: cannot write {s} ({s})\n", .{ path, @errorName(err) });
        return 1;
    };
    try out.print("{s}: {d} features and {d} answers\n", .{ path, features.documented.len, facts.documented.len });
    return 0;
}

test {
    _ = @import("features_command_tests.zig");
    _ = @import("told_lines_tests.zig");
}
