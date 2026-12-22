//! `show`, `outline` and the libraries, on a small checkout: our code, the
//! packages it pins (one of them beside an older copy), a vendored one and a
//! std of two files.
const std = @import("std");
const test_tree = @import("test_tree.zig");
const Tree = test_tree.Tree;
const expectHas = test_tree.expectHas;
const expectLacks = test_tree.expectLacks;

const gpa = std.testing.allocator;

const long_fn = blk: {
    @setEvalBranchQuota(1_000_000);
    var text: []const u8 = "/// Adds a hundred times.\npub fn longOne(x: u32) u32 {\n    var y = x;\n";
    for (0..100) |i| text = text ++ std.fmt.comptimePrint("    y += {d};\n", .{i});
    break :blk text ++ "    return y;\n}\n";
};

const long_type = blk: {
    @setEvalBranchQuota(1_000_000);
    var text: []const u8 = "/// Everything a world holds.\npub const World = struct {\n    /// How many.\n    count: u32 = 0,\n";
    for (0..40) |i| text = text ++ std.fmt.comptimePrint("\n    /// Step {d}.\n    pub fn step{d}(self: *World) void {{\n        self.count += {d};\n    }}\n", .{ i, i, i });
    break :blk text ++ "};\n";
};

const many_decls = blk: {
    @setEvalBranchQuota(1_000_000);
    var text: []const u8 = "//! A crowded file.\nconst std = @import(\"std\");\nconst Allocator = std.mem.Allocator;\n";
    for (0..30) |i| text = text ++ std.fmt.comptimePrint("/// Public {d}.\npub fn open{d}() void {{}}\nfn helper{d}() void {{}}\nconst limit{d} = {d};\n", .{ i, i, i, i, i });
    for (0..30) |i| text = text ++ std.fmt.comptimePrint("test \"case {d} holds\" {{}}\n", .{i});
    break :blk text;
};

/// A file whose imports alone are longer than an answer.
const many_imports = blk: {
    @setEvalBranchQuota(1_000_000);
    var text: []const u8 = "//! Every part in one place.\n";
    for (0..400) |i| text = text ++ std.fmt.comptimePrint("const a_part_of_the_game{d} = @import(\"part{d}.zig\");\n", .{ i, i });
    break :blk text ++ "/// The way in.\npub fn open() void {}\n";
};

const files = [_]test_tree.File{
    .{ "build.zig", "const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n    _ = b.path(\"src/core.zig\");\n}\n" },
    .{ ".zigversion", "0.1\n" },
    .{
        "build.zig.zon",
        \\.{
        \\    .name = .game,
        \\    .dependencies = .{
        \\        .vmath = .{ .path = "vendor/vmath" },
        \\        // The design system brings the toolkit.
        \\        .kit = .{
        \\            .url = "git+https://example.com/kit#1",
        \\            .hash = "kit-2.0-new",
        \\        },
        \\        .zgpu = .{ .url = "x", .hash = "zgpu-1.0" },
        \\        .boxes = .{ .url = "x", .hash = "boxes-3" },
        \\        .unused = .{ .url = "x", .hash = "unused-1.0" },
        \\    },
        \\    .paths = .{ "src" },
        \\}
        \\
    },
    .{
        "src/session.zig",
        \\//! The session.
        \\const std = @import("std");
        \\const ticks = @import("ticks.zig");
        \\
        \\/// The live project and its world.
        \\pub const Session = struct {
        \\    /// Frames run so far.
        \\    frame: u64 = 0,
        \\
        \\    pub const advance = ticks.advance;
        \\
        \\    /// Forget every frame.
        \\    ///
        \\    /// Twice is as good as once.
        \\    pub fn reset(self: *Session) void {
        \\        self.frame = 0;
        \\    }
        \\};
        \\
        \\test "a session resets" {}
        \\
    },
    .{
        "src/ticks.zig",
        \\const Session = @import("session.zig").Session;
        \\
        \\/// Step the simulation.
        \\pub fn advance(self: *Session) u32 {
        \\    self.frame += 1;
        \\    return 1;
        \\}
        \\
        \\pub fn reset() void {}
        \\
    },
    .{
        "src/pane.zig",
        \\const k = @import("kit");
        \\const vm = @import("vmath");
        \\const gpu = @import("gpu");
        \\const b2 = @import("boxes");
        \\
        \\pub fn tip() void {
        \\    k.tip("hi");
        \\    _ = vm.add(1, 2);
        \\    _ = gpu;
        \\    _ = b2.b2MakeBody(1);
        \\}
        \\
    },
    .{ "src/other_pane.zig", "const k = @import(\"kit\");\npub fn draw() void {\n    k.tip(\"there\");\n}\n" },
    .{ "src/long.zig", long_fn ++ "\n" ++ long_type },
    .{ "src/crowd.zig", many_decls },
    .{ "src/hub.zig", many_imports },
    .{ "vendor/vmath/build.zig", "pub fn build(b: anytype) void {\n    _ = b.addModule(\"root\", .{\n        .root_source_file = b.path(\"src/root.zig\"),\n    });\n}\n" },
    .{ "vendor/vmath/src/root.zig", "/// The sum.\npub fn add(a: f32, b: f32) f32 {\n    return a + b;\n}\n\npub fn reset() void {}\n" },
    .{ "zig-pkg/kit-2.0-new/build.zig", "pub fn build(b: anytype) void {\n    const kit_mod = b.addModule(\"kit\", .{\n        .root_source_file = b.path(\"src/kit.zig\"),\n    });\n    _ = kit_mod;\n}\n" },
    .{ "zig-pkg/kit-2.0-new/build.zig.zon", ".{ .name = .kit, .dependencies = .{ .toolkit = .{ .url = \"x\", .hash = \"toolkit-5-pinned\" } } }\n" },
    .{
        "zig-pkg/kit-2.0-new/src/kit.zig",
        \\const toolkit = @import("toolkit");
        \\pub const tip = @import("tip.zig").tip;
        \\pub const Font = toolkit.Font;
        \\pub const tip_file = @import("tip.zig");
        \\
    },
    .{ "zig-pkg/kit-2.0-new/src/tip.zig", "/// Words beside the pointer.\npub fn tip(text: []const u8) void {\n    _ = text;\n}\n\npub fn hidden() void {}\n\npub fn reset() void {}\n" },
    // An earlier pin's copy, still fetched.
    .{ "zig-pkg/kit-1.0-old/src/kit.zig", "pub fn tip(old: bool) void {\n    _ = old;\n}\n" },
    .{ "zig-pkg/toolkit-5-pinned/src/toolkit.zig", "/// A face and its size.\npub const Font = struct {\n    size: f32,\n\n    pub fn height(self: Font) f32 {\n        return self.size;\n    }\n};\n" },
    // C: the headers are in the one package of its own that is fetched.
    .{ "zig-pkg/zgpu-1.0/include/gpu.h", "#include <gpu/api.h>\n" },
    .{ "zig-pkg/zgpu-1.0/build.zig.zon", ".{ .name = .zgpu, .dependencies = .{ .gpu_windows = .{ .url = \"x\", .hash = \"N-not-fetched\" }, .gpu_linux = .{ .url = \"x\", .hash = \"N-fetched\" } } }\n" },
    .{ "zig-pkg/N-fetched/include/gpu/api.h", "/** A GPU. */\ntypedef struct GpuDeviceImpl* GpuDevice;\n\ntypedef enum GpuUse {\n    GpuUse_Copy = 1,\n} GpuUse;\n" },
    .{ "zig-pkg/boxes-3/include/boxes/boxes.h", "/// Make a body.\nBOX_API int b2MakeBody( int world );\n" },
    .{ "vendor/miniaudio/miniaudio.h", "#define MA_MAX 4\nMA_API void ma_play(int sound);\n" },
    .{ "zig-pkg/unused-1.0/src/root.zig", "pub fn neverSeen() void {}\n" },
    .{ ".std/std.zig", "pub const Io = @import(\"Io.zig\");\npub const ArrayList = @import(\"list.zig\").ArrayList;\npub const mem = @import(\"mem.zig\");\n" },
    .{ ".std/Io.zig", "pub const Dir = @import(\"Io/Dir.zig\");\n" },
    .{ ".std/Io/Dir.zig", "handle: i32,\n\n/// Open a file in it.\npub fn openFile(dir: Dir, sub_path: []const u8) !void {\n    _ = dir;\n    _ = sub_path;\n}\n\nconst Dir = @This();\n" },
    .{ ".std/list.zig", "/// A growing array.\npub fn ArrayList(comptime T: type) type {\n    return Aligned(T, null);\n}\n\npub fn Aligned(comptime T: type, comptime a: ?u29) type {\n    _ = a;\n    return struct {\n        items: []T,\n\n        /// One more at the end.\n        pub fn append(self: *@This(), item: T) !void {\n            _ = self;\n            _ = item;\n        }\n    };\n}\n" },
    .{ ".std/mem.zig", "pub const Allocator = struct { ptr: *anyopaque };\npub fn reset() void {}\npub fn onlyInStd() void {}\n" },
};

// ─── show ────────────────────────────────────────────────────────────────────

test "graph show: a fn's whole source with its doc comment, exactly as written" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const answer = try tree.ask(&.{ "show", "Session.reset" });
    defer gpa.free(answer);
    try std.testing.expectEqualStrings(
        \\src/session.zig:12-17 Session.reset
        \\    /// Forget every frame.
        \\    ///
        \\    /// Twice is as good as once.
        \\    pub fn reset(self: *Session) void {
        \\        self.frame = 0;
        \\    }
        \\
    , answer);
}

test "graph show: several names in one call, an alias shown as what it names" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const answer = try tree.ask(&.{ "show", "Session.advance", "Session.frame", "a session resets" });
    defer gpa.free(answer);
    try expectHas(answer, "src/ticks.zig:3-7 advance (= Session.advance, src/session.zig:10)\n/// Step the simulation.\npub fn advance(self: *Session) u32 {\n");
    try expectHas(answer, "src/session.zig:7-8 Session.frame\n    /// Frames run so far.\n    frame: u64 = 0,\n");
    try expectHas(answer, "src/session.zig:20-20 test \"a session resets\"\ntest \"a session resets\" {}\n");
}

test "graph show: a name declared in several places shows the likeliest and lists the others" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    try tree.expect(&.{ "show", "reset" }, &.{
        "src/session.zig:12-17 Session.reset\n",
        "also named reset: reset src/ticks.zig:9\n",
        "also in the libraries: vendor/vmath/src/root.zig:6, kit/src/tip.zig:8, std/mem.zig:2\n",
    });
}

test "graph show: of two types with one name, the one the code uses; a file's own name for it is no other" {
    var tree = try Tree.init(&(files ++ [_]test_tree.File{
        .{ "src/a_first.zig", "pub const Session = struct { id: u8 };\n" },
        .{ "src/user.zig", "const Session = @import(\"session.zig\").Session;\npub fn use(s: *Session) void {\n    s.reset();\n}\n" },
    }));
    defer tree.deinit();
    const answer = try tree.ask(&.{ "show", "Session" });
    defer gpa.free(answer);
    try expectHas(answer, "src/session.zig:5-18 Session\n");
    try expectHas(answer, "also named Session: Session src/a_first.zig:1\n");
    try tree.expect(&.{ "def", "Session" }, &.{"def Session: 2 hits, and 2 files whose own `Session` is one of these\nsrc/session.zig:6  "});
    try tree.expect(&.{ "def", "Session", "--all" }, &.{"def Session: 4 hits\n"});
}

test "graph show: file:line is the declaration that line is in, from a pasted error too" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const inside = "src/ticks.zig:3-7 advance\n/// Step the simulation.\n";
    try tree.expect(&.{ "show", "src/ticks.zig:5" }, &.{inside});
    try tree.expect(&.{ "show", "ticks.zig:3" }, &.{inside});
    try tree.expect(&.{ "show", "src/ticks.zig:5:10: error: expected type 'u32', found 'bool'" }, &.{inside});
    try tree.expect(&.{ "show", "/home/dev/checkout/src/ticks.zig:6:5" }, &.{inside});
    try tree.expect(&.{ "show", "/opt/zig/lib/std/Io/Dir.zig:5:9" }, &.{"std/Io/Dir.zig:3-7 openFile\n/// Open a file in it.\n"});
    try tree.expect(&.{ "show", "zig-pkg/kit-2.0-new/src/tip.zig:3" }, &.{"kit/src/tip.zig:1-4 tip\n"});
    try tree.expect(&.{ "show", "src/ticks.zig:2" }, &.{"(line 2 is in no declaration)"});
    try tree.expect(&.{ "show", "src/ticks.zig:900" }, &.{"src/ticks.zig:900: the file has 9 lines"});
}

test "graph show: a range gives those lines" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const answer = try tree.ask(&.{ "show", "src/ticks.zig:4-5" });
    defer gpa.free(answer);
    try std.testing.expectEqualStrings("src/ticks.zig:4-5 in advance\npub fn advance(self: *Session) u32 {\n    self.frame += 1;\n", answer);
}

test "graph show: a long fn is cut at 60 lines and says how to see the rest" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const answer = try tree.ask(&.{ "show", "longOne" });
    defer gpa.free(answer);
    try expectHas(answer, "src/long.zig:1-105 longOne\n/// Adds a hundred times.\n");
    try expectHas(answer, "    y += 56;\n… 45 more lines: show src/long.zig:61-105\n");
    try expectLacks(answer, "y += 57;");
    try tree.expect(&.{ "show", "longOne", "--full" }, &.{"    y += 99;\n    return y;\n}\n"});
    // A line far inside it: the opening line, then the part around that line.
    const around = try tree.ask(&.{ "show", "src/long.zig:95" });
    defer gpa.free(around);
    try expectHas(around, "pub fn longOne(x: u32) u32 {\n…\n");
    try expectHas(around, "    y += 91;\n");
    try expectLacks(around, "    y += 20;\n");
}

test "graph show: a long type is its fields and signatures, whole on request" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const answer = try tree.ask(&.{ "show", "World" });
    defer gpa.free(answer);
    try expectHas(answer, "/// Everything a world holds.\npub const World = struct {\n");
    try expectHas(answer, " count: u32 = 0 — How many.\n");
    try expectHas(answer, " pub fn step39(self: *World) void — Step 39.\n");
    try expectHas(answer, "the whole source: show src/long.zig:");
    try expectLacks(answer, "self.count += 3;");
    try tree.expect(&.{ "show", "World", "--full" }, &.{"        self.count += 39;\n    }\n};\n"});
}

test "graph show: an answer never passes what an agent's shell shows" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const answer = try tree.ask(&.{ "show", "World", "World", "World", "World", "longOne", "Session", "--full" });
    defer gpa.free(answer);
    try std.testing.expect(answer.len < 10_000);
    try expectHas(answer, "no room left in this answer for:");
}

test "graph show: a miss names the nearest" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    try tree.expect(&.{ "show", "Session.resett" }, &.{"show Session.resett: nothing declared with that name. Nearest: reset"});
}

// ─── outline ─────────────────────────────────────────────────────────────────

test "graph outline: lines, signatures, docs, nested members and tests" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const answer = try tree.ask(&.{ "outline", "src/session.zig", "ticks.zig" });
    defer gpa.free(answer);
    try std.testing.expectEqualStrings(
        \\src/session.zig: 20 lines, 6 declarations, 1 test — The session.
        \\6-18 pub const Session = struct — The live project and its world.
        \\  8 frame: u64 = 0 — Frames run so far.
        \\  10 pub const advance = ticks.advance
        \\  15-17 pub fn reset(self: *Session) void — Forget every frame.
        \\20 test "a session resets"
        \\imports: std, ticks
        \\
        \\src/ticks.zig: 9 lines, 3 declarations, 0 tests
        \\4-7 pub fn advance(self: *Session) u32 — Step the simulation.
        \\9 pub fn reset() void
        \\imports: Session
        \\
    , answer);
}

test "graph outline: a crowded file folds to fit 60 lines and still names everything" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const answer = try tree.ask(&.{ "outline", "src/crowd.zig" });
    defer gpa.free(answer);
    try std.testing.expect(std.mem.count(u8, answer, "\n") <= 62);
    try expectHas(answer, "src/crowd.zig: 153 lines, 92 declarations, 30 tests — A crowded file.\n");
    try expectHas(answer, " pub fn open29() void — Public 29.\n");
    try expectHas(answer, "private fns: helper0 6, helper1 10");
    try expectHas(answer, "constants: limit0 7");
    try expectHas(answer, "tests: \"case 0 holds\" 124");
    try expectHas(answer, "other names: Allocator\n");
    try expectHas(answer, "complete: every declaration is above");
    const all = try tree.ask(&.{ "outline", "src/crowd.zig", "--all" });
    defer gpa.free(all);
    try expectHas(all, "fn helper17() void\n");
    try expectLacks(all, "private fns:");
}

test "graph outline: imports that are too many for an answer are counted, with the command that lists them" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const answer = try tree.ask(&.{ "outline", "src/hub.zig" });
    defer gpa.free(answer);
    try expectHas(answer, " pub fn open() void — The way in.\n");
    try expectHas(answer, "\nimports: 400 names (`imports src/hub.zig --all` lists them)\n");
    try expectHas(answer, "\ncomplete: every declaration is above, the imports by their number;");
    const all = try tree.ask(&.{ "outline", "src/hub.zig", "--all" });
    defer gpa.free(all);
    try expectHas(all, ", a_part_of_the_game399\n");
    // Few enough are named, as before.
    const few = try tree.ask(&.{ "outline", "src/crowd.zig" });
    defer gpa.free(few);
    try expectHas(few, "\nimports: std\n");
}

// ─── The libraries ───────────────────────────────────────────────────────────

test "graph libraries: a name is read from the library's root, at the pinned version" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const answer = try tree.ask(&.{ "def", "k.tip" });
    defer gpa.free(answer);
    try expectHas(answer, "def k.tip: 1 hit in the libraries, none in our code\nkit/src/kit.zig:2  pub const tip = @import(\"tip.zig\").tip\n");
    try expectHas(answer, "= kit/src/tip.zig:2  pub fn tip(text: []const u8) void\n      /// Words beside the pointer.\n");
    try expectHas(answer, "kit/ is zig-pkg/kit-2.0-new/\n");
    try expectLacks(answer, "old: bool");
    // Through another package, a generic that returns another's, a file.
    try tree.expect(&.{ "show", "kit.Font.height" }, &.{"toolkit/src/toolkit.zig:5-7 Font.height\n"});
    try tree.expect(&.{ "show", "std.ArrayList.append" }, &.{"std/list.zig:11-15 Aligned.append\n        /// One more at the end.\n"});
    try tree.expect(&.{ "def", "std.Io.Dir.openFile" }, &.{"std/Io/Dir.zig:4  pub fn openFile(dir: Dir, sub_path: []const u8) !void\n    /// Open a file in it.\nstd/ is /opt/zig/lib/std/\n"});
    try tree.expect(&.{ "show", "std.Io.Dir" }, &.{"std/Io/Dir.zig: 9 lines, 3 declarations"});
    try tree.expect(&.{ "show", "vm.add" }, &.{"vendor/vmath/src/root.zig:1-4 add\n/// The sum.\n"});
    try tree.expect(&.{ "outline", "kit/src/tip.zig" }, &.{"2-4 pub fn tip(text: []const u8) void — Words beside the pointer.\n"});
    // Not reached from the root, but in the package.
    try tree.expect(&.{ "def", "kit.hidden" }, &.{"kit/src/tip.zig:6  pub fn hidden() void\n"});
}

test "graph libraries: a C library is its headers" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const answer = try tree.ask(&.{ "def", "gpu.GpuDevice" });
    defer gpa.free(answer);
    try expectHas(answer, "zgpu/include/gpu/api.h:2  typedef struct GpuDeviceImpl* GpuDevice;\n    /// A GPU.\nzgpu/ is zig-pkg/N-fetched/\n");
    try tree.expect(&.{ "show", "b2.b2MakeBody" }, &.{"boxes/include/boxes/boxes.h:1-2 b2MakeBody\n/// Make a body.\nBOX_API int b2MakeBody( int world );\n"});
    try tree.expect(&.{ "show", "gpu.GpuUse_Copy" }, &.{"GpuUse.GpuUse_Copy\n    GpuUse_Copy = 1,\n"});
    try tree.expect(&.{ "show", "vendor/miniaudio/miniaudio.h:2" }, &.{"miniaudio/miniaudio.h:2-2 ma_play\n"});
    try tree.expect(&.{ "outline", "api.h" }, &.{"4-6 typedef enum GpuUse\n  5 GpuUse_Copy = 1\n"});
}

test "graph libraries: a query about our own files says so for a library's, also after one that read it" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    for ([_][]const u8{ "imports", "importers", "tests" }) |query| {
        const answer = try tree.ask(&.{ "def", "std.ArrayList", "--", query, "std/std.zig" });
        defer gpa.free(answer);
        try expectHas(answer, "std/std.zig: no such file in our own code");
    }
}

test "graph libraries: our own declarations come first, the libraries' are one line" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const answer = try tree.ask(&.{ "def", "reset" });
    defer gpa.free(answer);
    try expectHas(answer, "def reset: 2 hits\nsrc/session.zig:15  ");
    try expectHas(answer, "also in the libraries: vendor/vmath/src/root.zig:6, kit/src/tip.zig:8, std/mem.zig:2\n");
    try tree.expect(&.{ "def", "onlyInStd" }, &.{"def onlyInStd: 1 hit in the libraries, none in our code\nstd/mem.zig:3  "});
    // A pinned package no code imports is not searched.
    try tree.expect(&.{ "def", "neverSeen" }, &.{"nothing declared with that name"});
}

test "graph libraries: refs --in searches one library, refs alone only our code" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    const ours = try tree.ask(&.{ "refs", "tip" });
    defer gpa.free(ours);
    try expectHas(ours, "src/pane.zig:7 tip: k.tip(\"hi\");");
    try expectLacks(ours, "kit/src");
    try tree.expect(&.{ "refs", "Font", "--in", "kit" }, &.{"kit/src/kit.zig:3 Font: pub const Font = toolkit.Font;"});
    try tree.expect(&.{ "refs", "Font", "--in", "nothing" }, &.{"no library `nothing`:"});
}

// ─── Several queries ─────────────────────────────────────────────────────────

test "graph: several queries in one command, one wrong one among them" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    try tree.expect(&.{ "show", "Session.reset", "--", "bogus", "--", "refs", "frame", "--no-tests", "--", "def", "advance", "reset" }, &.{
        "src/session.zig:12-17 Session.reset\n",
        "\ngraph: unknown query `bogus`",
        "\nrefs frame: ",
        "\ndef advance: ",
        "\ndef reset: ",
    });
}

test "graph: show, outline, calls and examples are text: --json says so instead of printing text" {
    var tree = try Tree.init(&files);
    defer tree.deinit();
    for ([_][]const u8{ "show", "outline", "calls", "examples" }) |query| {
        try tree.expect(&.{ query, "src/a.zig", "--json" }, &.{"has no --json: its answer is text"});
    }
}
