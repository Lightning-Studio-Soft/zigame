//! `callers`, `calls` and `refs Type.method` on a small tree: calls through a
//! variable, an alias, another name, a decl literal and a library, beside
//! other types' fns of the same name.
const std = @import("std");
const test_tree = @import("test_tree.zig");
const Tree = test_tree.Tree;
const expectHas = test_tree.expectHas;
const expectLacks = test_tree.expectLacks;

const gpa = std.testing.allocator;

const files = [_]test_tree.File{
    // The browser build has its own `boxes`, as the engine's has its `wgpu`.
    .{
        "build.zig",
        \\pub fn build(b: *std.Build) void {
        \\    const web_boxes = b.createModule(.{
        \\        .root_source_file = b.path("src/web_boxes.zig"),
        \\    });
        \\    web.addImport("boxes", web_boxes);
        \\}
        \\
    },
    .{ "build.zig.zon", ".{ .name = .game, .dependencies = .{ .boxes = .{ .url = \"x\", .hash = \"boxes-3\" } } }\n" },
    .{ "zig-pkg/boxes-3/include/boxes/boxes.h", "BOX_API int b2Step( int world );\n" },
    .{ "src/web_boxes.zig", "pub extern \"boxes\" fn b2Step(world: c_int) c_int;\n" },
    .{ "src/physics.zig", "const b2 = @import(\"boxes\");\npub fn step(world: c_int) void {\n    _ = b2.b2Step(world);\n}\n" },
    .{ ".std/std.zig", "pub const mem = @import(\"mem.zig\");\n" },
    .{ ".std/mem.zig", "pub const Allocator = struct {\n    /// Give it back.\n    pub fn free(a: Allocator, memory: anytype) void {\n        _ = a;\n        _ = memory;\n    }\n};\n" },
    .{
        "src/tick_ops.zig",
        \\const std = @import("std");
        \\const Session = @import("session.zig").Session;
        \\/// One frame.
        \\pub fn advance(self: *Session, seconds: f64) u32 {
        \\    prepare(self);
        \\    self.reset();
        \\    self.reset();
        \\    self.gpa.free(self.trail);
        \\    self.vtable.draw(seconds);
        \\    const made: Session = .init(self.gpa);
        \\    _ = made;
        \\    return @intFromFloat(seconds);
        \\}
        \\fn prepare(self: *Session) void {
        \\    _ = self;
        \\}
        \\
    },
    .{
        "src/session.zig",
        \\const std = @import("std");
        \\const tick_ops = @import("tick_ops.zig");
        \\pub const Session = struct {
        \\    gpa: std.mem.Allocator,
        \\    trail: []u8,
        \\    vtable: *const VTable,
        \\    pub const VTable = struct { draw: *const fn (f64) void };
        \\    pub const advance = tick_ops.advance;
        \\    pub fn init(gpa: std.mem.Allocator) Session {
        \\        return .{ .gpa = gpa, .trail = &.{}, .vtable = undefined };
        \\    }
        \\    pub fn reset(self: *Session) void {
        \\        self.trail = &.{};
        \\    }
        \\};
        \\
    },
    .{ "src/drawer.zig", "pub const Drawer = struct {\n    pub fn advance(self: *Drawer, dt: f32) void {\n        _ = self;\n        _ = dt;\n    }\n};\n" },
    .{
        "src/host.zig",
        \\const tick_ops = @import("tick_ops.zig");
        \\const Session = @import("session.zig").Session;
        \\const Drawer = @import("drawer.zig").Drawer;
        \\const step = tick_ops.advance;
        \\pub fn run(session: *Session, drawer: *Drawer) void {
        \\    _ = session.advance(1);
        \\    _ = session.advance(2);
        \\    drawer.advance(1);
        \\}
        \\pub fn any(thing: anytype) void {
        \\    thing.advance(1);
        \\}
        \\pub fn renamed(session: *Session) void {
        \\    _ = step(session, 1);
        \\}
        \\pub fn unrelated(room: f32) f32 {
        \\    const advance = room / 2;
        \\    return advance;
        \\}
        \\pub const hook: *const fn (*Session, f64) u32 = tick_ops.advance;
        \\
    },
    .{
        "src/host_tests.zig",
        \\const Session = @import("session.zig").Session;
        \\test "a frame" {
        \\    var session: Session = .init(undefined);
        \\    _ = session.advance(1);
        \\}
        \\
    },
};

test "graph callers: the fns that call it, through a variable, an alias and another name; not another type's" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const answer = try tree.ask(&.{ "callers", "Session.advance" });
    defer gpa.free(answer);
    try std.testing.expectEqualStrings(
        \\callers Session.advance: 2 fns call src/tick_ops.zig:4 advance, 1 may
        \\  src/host.zig:6 run x2: _ = session.advance(1);
        \\  src/host.zig:14 renamed: _ = step(session, 1);
        \\maybe (the parser cannot tell the receiver's type):
        \\  src/host.zig:11 any: thing.advance(1);
        \\tests: 1 call in 1 file: src/host_tests.zig 1 (--tests lists them)
        \\passed on, not called: src/host.zig:20 hook: pub const hook: *const fn (*Session, f64) u32 = tick_ops.advance;
        \\left out, another of that name: Drawer.advance 1
        \\complete: every call by that name, and by step, hook, in the 4 files that can see src/tick_ops.zig (of 8)
        \\
    , answer);
    // The same fn by its own name.
    const direct = try tree.ask(&.{ "callers", "tick_ops.advance" });
    defer gpa.free(direct);
    try std.testing.expectEqualStrings(answer["callers Session.advance: ".len..], direct["callers tick_ops.advance: ".len..]);
    try tree.expect(&.{ "callers", "Session.advance", "--tests" }, &.{"tests:\n  src/host_tests.zig:4 test \"a frame\": _ = session.advance(1);\n"});
}

test "graph callers: a decl literal is a call, a library's fn has callers, a fn none" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    try tree.expect(&.{ "callers", "Session.init" }, &.{ "1 fn calls src/session.zig:9 Session.init", "  src/tick_ops.zig:10 advance: const made: Session = .init(self.gpa);\n", "tests: 1 call in 1 file" });
    try tree.expect(&.{ "callers", "std.mem.Allocator.free" }, &.{ "1 fn calls std/mem.zig:3 Allocator.free", "  src/tick_ops.zig:8 advance: self.gpa.free(self.trail);\n" });
    try tree.expect(&.{ "callers", "host.run" }, &.{"callers host.run: nothing calls src/host.zig:5 run"});
    try tree.expect(&.{ "callers", "Session.trail" }, &.{"callers Session.trail: src/session.zig:5 is a field, not a fn; `refs Session.trail` lists its uses\n"});
    try tree.expect(&.{ "callers", "nothing" }, &.{"callers nothing: nothing declared with that name"});
}

test "graph callers: a C library's fn is known by its module, the browser build's own copy of it too" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const caller = "  src/physics.zig:3 step: _ = b2.b2Step(world);\n";
    try tree.expect(&.{ "callers", "web_boxes.b2Step" }, &.{ "1 fn calls src/web_boxes.zig:1 b2Step\n", caller });
    try tree.expect(&.{ "callers", "boxes.b2Step" }, &.{ "1 fn calls boxes/include/boxes/boxes.h:1 b2Step\n", caller, "in our 8 files\n" });
    try tree.expect(&.{ "calls", "physics.step" }, &.{"calls 1 fn\nlibraries: b2.b2Step 3\n"});
    try tree.expect(&.{ "calls", "boxes.b2Step" }, &.{"its body is not here"});
}

test "graph: a wrong first part says where the name is; a whole query may be quoted" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    try tree.expect(&.{ "callers", "host.prepare" }, &.{"nothing declared with that name; there is prepare src/tick_ops.zig:14\n"});
    try tree.expect(&.{"refs advance --tests"}, &.{"complete: every mention of advance in tests"});
}

test "graph calls: what a fn calls, each with its signature; a call through a pointer is said" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const answer = try tree.ask(&.{ "calls", "Session.advance" });
    defer gpa.free(answer);
    try std.testing.expectEqualStrings(
        \\calls Session.advance: src/tick_ops.zig:4-13 advance calls 4 fns
        \\  src/tick_ops.zig:14 fn prepare(self: *Session) void — line 5
        \\  src/session.zig:12 Session: pub fn reset(self: *Session) void — line 6, 7
        \\  src/session.zig:9 Session: pub fn init(gpa: std.mem.Allocator) Session — line 10
        \\libraries: std.Allocator.free 8
        \\cannot follow (a fn pointer, `anytype` or a generic): self.vtable.draw 9
        \\complete: every call in its body is above; builtins are left out
        \\
    , answer);
    try tree.expect(&.{ "calls", "Session.reset" }, &.{"Session.reset calls nothing"});
}

test "graph refs: a method by its receiver's type, every mention; a bare name by name" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const typed = try tree.ask(&.{ "refs", "Session.advance" });
    defer gpa.free(typed);
    for ([_][]const u8{
        "refs Session.advance: the fn src/tick_ops.zig:4 advance, 7 mentions, 1 maybe\n",
        "  src/host.zig:6 run: _ = session.advance(1);\n",
        "  src/host.zig:7 run: _ = session.advance(2);\n",
        "  src/session.zig:8 Session.advance: pub const advance = tick_ops.advance;\n",
        "  src/host.zig:4 step: const step = tick_ops.advance;\n",
        "maybe (the parser cannot tell the receiver's type):\n  src/host.zig:11 any: thing.advance(1);\n",
        "tests:\n  src/host_tests.zig:4 test \"a frame\": _ = session.advance(1);\n",
        "left out, another of that name: Drawer.advance 1\n",
    }) |needle| try expectHas(typed, needle);
    try expectLacks(typed, "drawer.advance(1)");
    try expectLacks(typed, "room / 2");
    const bare = try tree.ask(&.{ "refs", "advance" });
    defer gpa.free(bare);
    try expectHas(bare, "drawer.advance(1)");
    try expectHas(bare, "complete: every mention of advance in the");
}
