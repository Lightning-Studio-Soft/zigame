//! The command line's trust question (`trust_prompt.zig`): who is asked, who
//! is not, and what an answer means.
const std = @import("std");
const trust_prompt = @import("trust_prompt.zig");
const trust = @import("../project/trust.zig");

const expectEqual = std.testing.expectEqual;
const expect = std.testing.expect;

test "a folder with nothing of its own to run, or already trusted, is trusted without a question" {
    try expectEqual(trust_prompt.Decision.trusted, trust_prompt.decide(.{ .items = 0, .standing = .unknown }));
    try expectEqual(trust_prompt.Decision.trusted, trust_prompt.decide(.{ .items = 0, .standing = .unknown, .interactive = true }));
    try expectEqual(trust_prompt.Decision.trusted, trust_prompt.decide(.{ .items = 3, .standing = .trusted }));
    try expectEqual(trust_prompt.Decision.trusted, trust_prompt.decide(.{ .items = 3, .standing = .trusted, .interactive = true }));
}

test "a folder that could run something asks at a terminal, and never blocks a script" {
    // At a terminal: asked, whether never trusted or changed since.
    try expectEqual(trust_prompt.Decision.ask, trust_prompt.decide(.{ .items = 2, .standing = .unknown, .interactive = true }));
    try expectEqual(trust_prompt.Decision.ask, trust_prompt.decide(.{ .items = 2, .standing = .changed, .interactive = true }));
    // Nobody to ask (CI, a pipe): untrusted, not a question it would wait on.
    try expectEqual(trust_prompt.Decision.untrusted, trust_prompt.decide(.{ .items = 2, .standing = .unknown }));
    try expectEqual(trust_prompt.Decision.untrusted, trust_prompt.decide(.{ .items = 2, .standing = .changed }));
    // --trust is the person's answer given ahead: trusted and remembered, asked or not.
    try expectEqual(trust_prompt.Decision.trust_and_remember, trust_prompt.decide(.{ .items = 2, .standing = .unknown, .flag = true }));
    try expectEqual(trust_prompt.Decision.trust_and_remember, trust_prompt.decide(.{ .items = 2, .standing = .changed, .flag = true, .interactive = true }));
}

fn answer(input: []const u8) !bool {
    const items = [_]trust.Item{
        .{ .kind = .hook, .file = ".claude/settings.json", .text = "SessionStart hook: echo hi", .key = "hook" },
        .{ .kind = .native_code, .file = "src/root.zig", .text = "native code built and loaded", .key = "native" },
    };
    var reader: std.Io.Reader = .fixed(input);
    var out_buffer: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&out_buffer);
    const yes = try trust_prompt.ask(&reader, &writer, "C:\\games\\cloned", .unknown, &items);
    // The question always lists what the folder could run and names the folder.
    const shown = writer.buffered();
    try expect(std.mem.indexOf(u8, shown, "SessionStart hook: echo hi") != null);
    try expect(std.mem.indexOf(u8, shown, "src/root.zig") != null);
    try expect(std.mem.indexOf(u8, shown, "C:\\games\\cloned") != null);
    try expect(std.mem.indexOf(u8, shown, "[y/N]") != null);
    return yes;
}

test "only a y or a yes trusts; enter, anything else or no input at all does not" {
    try expect(try answer("y\n"));
    try expect(try answer("Y\r\n"));
    try expect(try answer("  yes \n"));
    try expect(!(try answer("\n")));
    try expect(!(try answer("n\n")));
    try expect(!(try answer("sure\n")));
    // The end of the input (stdin closed) is a no, never a hang or a yes.
    try expect(!(try answer("")));
}

test "a long list is cut, saying how many more there are" {
    var items: [trust_prompt.max_listed + 3]trust.Item = undefined;
    for (&items) |*item| item.* = .{ .kind = .project_tool, .file = "tools/a.lua", .text = "tool", .key = "k" };
    var reader: std.Io.Reader = .fixed("\n");
    var out_buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&out_buffer);
    _ = try trust_prompt.ask(&reader, &writer, "/p", .changed, &items);
    try expect(std.mem.indexOf(u8, writer.buffered(), "and 3 more") != null);
    try expect(std.mem.indexOf(u8, writer.buffered(), "changed since you trusted it") != null);
}
