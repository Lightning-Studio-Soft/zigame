//! `examples` on a small tree: the smallest uses first, code before tests,
//! each with the statements around it.
const std = @import("std");
const test_tree = @import("test_tree.zig");
const Tree = test_tree.Tree;
const expectHas = test_tree.expectHas;
const expectLacks = test_tree.expectLacks;

const gpa = std.testing.allocator;

const files = [_]test_tree.File{
    .{ "build.zig.zon", ".{ .name = .game, .dependencies = .{ .boxes = .{ .url = \"x\", .hash = \"boxes-3\" }, .kit = .{ .url = \"x\", .hash = \"kit-1\" } } }\n" },
    .{ "zig-pkg/kit-1/src/root.zig", "pub const Crate = struct {};\npub fn crate() !Crate {\n    return .{};\n}\n" },
    .{ "src/crates.zig", "const kit = @import(\"kit\");\npub fn one() void {\n    _ = kit.crate();\n}\n" },
    .{ "zig-pkg/boxes-3/include/boxes/boxes.h", "typedef struct b2Def {\n    int size;\n} b2Def;\nBOX_API int b2Step( b2Def def );\n" },
    .{
        "src/tip.zig",
        \\/// A label by the pointer.
        \\pub const Tip = struct {
        \\    text: []const u8 = "",
        \\    pub fn open(text: []const u8) Tip {
        \\        return .{ .text = text };
        \\    }
        \\    pub fn draw(self: Tip) void {
        \\        _ = self;
        \\    }
        \\};
        \\pub fn tip(where: u32) Tip {
        \\    _ = where;
        \\    return .{};
        \\}
        \\
    },
    .{
        "src/big.zig",
        \\const tips = @import("tip.zig");
        \\const b2 = @import("boxes");
        \\pub fn pane(rows: []const u32) void {
        \\    var total: u32 = 0;
        \\    for (rows) |row| total += row;
        \\    const place = total * 2;
        \\    tips.tip(
        \\        place,
        \\    ).draw();
        \\    total = 0;
        \\    while (total < 10) {
        \\        total += 1;
        \\    }
        \\    _ = b2.b2Step(b2.b2Def{ .size = 1 });
        \\}
        \\
    },
    .{
        "src/small.zig",
        \\const tips = @import("tip.zig");
        \\const Tip = tips.Tip;
        \\pub fn hint() void {
        \\    tips.tip(1).draw();
        \\}
        \\pub fn keep(tip: Tip) Tip {
        \\    return tip;
        \\}
        \\pub fn opened() void {
        \\    const shown: Tip = .open("a");
        \\    shown.draw();
        \\}
        \\
    },
    .{ "src/rows.zig", "pub const Rows = struct { n: u8 = 0 };\npub fn rows() ?Rows {\n    return null;\n}\n" },
    .{ "src/tip_tests.zig", "const tips = @import(\"tip.zig\");\ntest \"a tip\" {\n    tips.tip(0).draw();\n}\n" },
};

test "graph examples: the smallest uses first, each with the statements around it, a test's last and marked" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const answer = try tree.ask(&.{ "examples", "tip.tip" });
    defer gpa.free(answer);
    try std.testing.expectEqualStrings(
        \\examples tip.tip: 3 of 3 uses of src/tip.zig:11  pub fn tip(where: u32) Tip
        \\
        \\src/small.zig:3-5 hint
        \\pub fn hint() void {
        \\    tips.tip(1).draw();
        \\}
        \\
        \\src/big.zig:6-10 pane
        \\const place = total * 2;
        \\tips.tip(
        \\    place,
        \\).draw();
        \\total = 0;
        \\
        \\src/tip_tests.zig:2-4 test "a tip" (a test)
        \\test "a tip" {
        \\    tips.tip(0).draw();
        \\}
        \\
    , answer);
    const one = try tree.ask(&.{ "examples", "tip.tip", "--limit", "1" });
    defer gpa.free(one);
    try expectHas(one, "1 of 3 uses");
    try expectLacks(one, "src/big.zig");
}

test "graph examples: a type is used where it is made, not where it is a parameter" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const answer = try tree.ask(&.{ "examples", "Tip", "--limit", "1" });
    defer gpa.free(answer);
    try expectHas(answer, "src/small.zig:9-12 opened\n");
    // A C library's, by its module's name; and the misses.
    try tree.expect(&.{ "examples", "boxes.b2Def" }, &.{ "1 of 1 use of boxes/include/boxes/boxes.h:1", "_ = b2.b2Step(b2.b2Def{ .size = 1 });" });
    try tree.expect(&.{ "examples", "boxes.b2Step" }, &.{"_ = b2.b2Step(b2.b2Def{ .size = 1 });"});
    try tree.expect(&.{ "examples", "small.hint" }, &.{"examples small.hint: nothing of ours uses src/small.zig:3  pub fn hint() void\n"});
    try tree.expect(&.{ "examples", "Rows" }, &.{"1 of 1 use of src/rows.zig:1  pub const Rows = struct\n"});
    try tree.expect(&.{ "examples", "Tip.text" }, &.{"is a field; `refs Tip.text` lists its uses"});
    // Nobody names it: the fn that returns one is what to look for.
    try tree.expect(&.{ "examples", "kit.Crate" }, &.{"nothing of ours uses kit/src/root.zig:1  pub const Crate = struct\nfns that return one: crate kit/src/root.zig:2\n"});
    try tree.expect(&.{ "examples", "nothing" }, &.{"nothing declared with that name"});
}
