//! `tools/graph` on this checkout: answers that stay true while the tree
//! changes around them. The index is the checkout's own
//! (`.zig-cache/graph/`), so after the first test the rest are warm.
const std = @import("std");
const cli = @import("cli.zig");
const shared = @import("shared.zig");
const graph_repo = @import("graph_repo");

const gpa = std.testing.allocator;
const io = std.testing.io;

const Repo = struct {
    root: std.Io.Dir,
    cache: std.Io.Dir,
    std_dir: std.Io.Dir,

    fn open() !Repo {
        const root_path = std.fs.path.dirname(graph_repo.build_zig) orelse ".";
        var root = try std.Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true });
        errdefer root.close(io);
        var std_dir = try pinnedStd(root);
        errdefer std_dir.close(io);
        return .{ .root = root, .cache = try root.createDirPathOpen(io, shared.cache_path, .{}), .std_dir = std_dir };
    }

    fn close(repo: *Repo) void {
        repo.cache.close(io);
        repo.std_dir.close(io);
        repo.root.close(io);
    }

    /// The checkout's own cache only: a test writes nothing another worktree
    /// reads.
    fn ask(repo: *Repo, args: []const []const u8) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        _ = try cli.run(gpa, io, .{ .root = repo.root, .cache = repo.cache, .std_dir = repo.std_dir, .std_version = @import("builtin").zig_version_string }, args, &out.writer);
        return out.toOwnedSlice();
    }

    fn expect(repo: *Repo, args: []const []const u8, needles: []const []const u8) !void {
        const answer = try repo.ask(args);
        defer gpa.free(answer);
        for (needles) |needle| try expectHas(answer, needle);
    }
};

/// The `lib/std` of the Zig in `.zigversion`, found where `tools/zig` looks.
fn pinnedStd(root: std.Io.Dir) !std.Io.Dir {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    const version = std.mem.trim(u8, try root.readFileAlloc(io, ".zigversion", arena, .limited(1024)), " \r\n");
    const environ = std.testing.environ;
    if (environ.getAlloc(arena, "ZIG_PINNED")) |exe| {
        const path = try std.fs.path.join(arena, &.{ std.fs.path.dirname(exe) orelse ".", "lib/std" });
        if (cwd.openDir(io, path, .{ .iterate = true })) |dir| return dir else |_| {}
    } else |_| {}
    const home = environ.getAlloc(arena, "HOME") catch "";
    const bases = [_][]const u8{ environ.getAlloc(arena, "ZIG_INSTALL_ROOT") catch "", "D:/Tools", try std.fs.path.join(arena, &.{ home, ".zig" }) };
    for (bases) |base| {
        if (base.len == 0) continue;
        for ([_][]const u8{ try std.fmt.allocPrint(arena, "zig-{s}", .{version}), "zig-master", version }) |folder| {
            var dir = cwd.openDir(io, try std.fs.path.join(arena, &.{ base, folder }), .{ .iterate = true }) catch continue;
            defer dir.close(io);
            if (dir.openDir(io, "lib/std", .{ .iterate = true })) |found| return found else |_| {}
            var it = dir.iterate();
            while (try it.next(io)) |entry| {
                if (entry.kind != .directory or std.mem.indexOf(u8, entry.name, version) == null) continue;
                return dir.openDir(io, try std.fs.path.join(arena, &.{ entry.name, "lib/std" }), .{ .iterate = true }) catch continue;
            }
        }
    }
    return error.PinnedZigNotFound;
}

fn expectHas(answer: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, answer, needle) == null) {
        std.debug.print("\n--- expected to find:\n{s}\n--- in:\n{s}\n---\n", .{ needle, answer });
        return error.TestExpectedEqual;
    }
}

test "graph real tree: def finds Session.advance where it is declared, and the fn behind it" {
    var repo = try Repo.open();
    defer repo.close();
    const answer = try repo.ask(&.{ "def", "Session.advance" });
    defer gpa.free(answer);
    try expectHas(answer, "src/ops/ops.zig:");
    try expectHas(answer, "pub const advance = tick_ops.advance\n");
    try expectHas(answer, "= src/ops/tick_ops.zig:");
    try expectHas(answer, "pub fn advance(self: *Session, real_seconds: f64) u32");
}

test "graph real tree: a test file reached only through another file's test {} block says so" {
    var repo = try Repo.open();
    defer repo.close();
    const answer = try repo.ask(&.{ "tests", "src/ops/ops_tests.zig" });
    defer gpa.free(answer);
    try expectHas(answer, "core `test`");
    try expectHas(answer, "reached only through src/ops/ops.zig's `test {}` block");
    try expectHas(answer, "-Dtest-filter=ops.ops_tests.test matches");
}

test "graph real tree: set_theme has every door" {
    var repo = try Repo.open();
    defer repo.close();
    const answer = try repo.ask(&.{ "cap", "/theme" });
    defer gpa.free(answer);
    try expectHas(answer, "cap set_theme");
    try expectHas(answer, "src/ops/settings_ops.zig:");
    try expectHas(answer, "src/mcp/settings_tools.zig:");
    try expectHas(answer, "zigame theme");
    try expectHas(answer, "docs/COMMANDS.md:");
    try expectHas(answer, "missing: none");
    // Its usage line names the agents by their constant.
    const joined = try repo.ask(&.{ "cap", "set_agent_model" });
    defer gpa.free(joined);
    try expectHas(joined, "zigame agent-model");
    try expectHas(joined, "missing: none");
}

test "graph real tree: the editor is not in the core tier, the ECS is" {
    var repo = try Repo.open();
    defer repo.close();
    const editor = try repo.ask(&.{ "imports", "src/editor/slash_commands.zig" });
    defer gpa.free(editor);
    try expectHas(editor, "the core tier cannot reach it");
    const world = try repo.ask(&.{ "imports", "src/ops/ops.zig" });
    defer gpa.free(world);
    try expectHas(world, "layer: core (src/core.zig");
}

test "graph real tree: who imports the ops layer's tick, and the doc that covers a folder" {
    var repo = try Repo.open();
    defer repo.close();
    const importers = try repo.ask(&.{ "importers", "src/ops/tick_ops.zig" });
    defer gpa.free(importers);
    try expectHas(importers, "\n  src/ops/ops.zig:");
    try expectHas(importers, "complete: every @import of src/ops/tick_ops.zig");
    const doc = try repo.ask(&.{ "doc", "src/net" });
    defer gpa.free(doc);
    try expectHas(doc, "read: docs/NETWORKING.md");
}

test "graph real tree: a filtered run's count, and a person-only capability" {
    var repo = try Repo.open();
    defer repo.close();
    const answer = try repo.ask(&.{ "tests", "src/net/ws_live_tests.zig" });
    defer gpa.free(answer);
    try expectHas(answer, "-Dtest-filter=ws_live_tests matches");
    try expectHas(answer, "unnamed `test {}` blocks always run");
    const undo = try repo.ask(&.{ "cap", "/undo" });
    defer gpa.free(undo);
    try expectHas(undo, "mcp   none by design: src/ops/api/tool_table.zig:");
    try expectHas(undo, "cli   zigame undo <dir>");
}

test "graph real tree: cap's docs line is the command's own line, with its text" {
    var repo = try Repo.open();
    defer repo.close();
    const answer = try repo.ask(&.{ "cap", "make_ragdoll" });
    defer gpa.free(answer);
    // Not the first `zigame scene` line of the block: the ragdoll command's.
    try expectHas(answer, "zigame scene <dir> ragdoll [--at x,y,z]");
    const docs_at = std.mem.indexOf(u8, answer, "  docs  docs/COMMANDS.md:") orelse return error.TestExpectedEqual;
    const docs_line = answer[docs_at..][0 .. std.mem.indexOfScalar(u8, answer[docs_at..], '\n') orelse answer.len - docs_at];
    try expectHas(docs_line, "zigame scene <dir> ragdoll");
}

test "graph real tree: refs Session.trusted reads the field through any variable" {
    var repo = try Repo.open();
    defer repo.close();
    const answer = try repo.ask(&.{ "refs", "Session.trusted", "--no-tests" });
    defer gpa.free(answer);
    try expectHas(answer, "refs Session.trusted: the field src/ops/ops.zig:");
    try expectHas(answer, "code, Session's (the receiver's type is Session):\n");
    try expectHas(answer, "complete: every `.trusted` outside tests in the ");
    // Another type's `trusted` (the clock's verdict, a signature's) is not Session's.
    try expectHas(answer, "left out, another type's: ");
}

test "graph real tree: show gives the fn behind Session.advance, whole, from a name or a line" {
    var repo = try Repo.open();
    defer repo.close();
    const by_name = try repo.ask(&.{ "show", "Session.advance" });
    defer gpa.free(by_name);
    try expectHas(by_name, "src/ops/tick_ops.zig:");
    try expectHas(by_name, " advance (= Session.advance, src/ops/ops.zig:");
    try expectHas(by_name, "\npub fn advance(self: *Session, real_seconds: f64) u32 {\n");
    try std.testing.expect(std.mem.endsWith(u8, by_name, "\n}\n"));
    // The line `def` gives, asked for by number.
    const def = try repo.ask(&.{ "def", "tick_ops.advance" });
    defer gpa.free(def);
    const at = std.mem.indexOf(u8, def, "src/ops/tick_ops.zig:") orelse return error.TestExpectedEqual;
    const by_line = try repo.ask(&.{ "show", std.mem.sliceTo(def[at..], ' ') });
    defer gpa.free(by_line);
    try std.testing.expectEqualStrings(by_name[std.mem.indexOfScalar(u8, by_name, '\n').?..], by_line[std.mem.indexOfScalar(u8, by_line, '\n').?..]);
}

test "graph real tree: the Session the code means is the ops layer's; it is shown as an outline" {
    var repo = try Repo.open();
    defer repo.close();
    const answer = try repo.ask(&.{ "show", "Session" });
    defer gpa.free(answer);
    try expectHas(answer[0..@min(answer.len, 200)], "src/ops/ops.zig:");
    try expectHas(answer, "pub const Session = struct {");
    try expectHas(answer, "also named Session:");
    try expectHas(answer, "src/blender/bridge.zig:");
    try std.testing.expect(answer.len < 10_000);
}

test "graph real tree: the largest file's outline names every top-level fn and stays in one screen" {
    var repo = try Repo.open();
    defer repo.close();
    const answer = try repo.ask(&.{ "outline", "src/ops/ops.zig" });
    defer gpa.free(answer);
    try expectHas(answer, "pub const Session = struct");
    try expectHas(answer, "complete: every declaration is above");
    try std.testing.expect(std.mem.count(u8, answer, "\n") <= 62);
    try std.testing.expect(answer.len < 10_000);
}

test "graph real tree: callers and calls of Session.advance go by type, not by name" {
    var repo = try Repo.open();
    defer repo.close();
    const answer = try repo.ask(&.{ "callers", "Session.advance", "--", "calls", "Session.advance" });
    defer gpa.free(answer);
    try expectHas(answer, " fns call src/ops/tick_ops.zig:");
    try expectHas(answer, "src/runtime/standalone.zig:");
    try expectHas(answer, " runWindowed: ");
    try expectHas(answer, "left out, another of that name: ");
    try std.testing.expect(std.mem.indexOf(u8, answer, "drawer.advance(") == null);
    try expectHas(answer, " stepsFor(real_seconds: f64, scale: f32) f64 — line ");
    try expectHas(answer, "complete: every call in its body is above");
    try repo.expect(&.{ "callers", "b2World_Step" }, &.{ " call", "src/physics/box2d_world.zig:" });
}

test "graph real tree: examples of a widget and of a std fn are our own code" {
    var repo = try Repo.open();
    defer repo.close();
    try repo.expect(&.{ "examples", "ds.tooltip" }, &.{ "examples ds.tooltip: 3 of ", "\nsrc/editor/", "\nds.tooltip(@src(), " });
    const answer = try repo.ask(&.{ "examples", "std.Io.Dir.openDir", "--limit", "2" });
    defer gpa.free(answer);
    try expectHas(answer, ": 2 of ");
    try expectHas(answer, ".openDir(");
    try std.testing.expect(std.mem.count(u8, answer, "\n") < 40);
}

test "graph real tree: the libraries answer at the versions build.zig.zon pins" {
    var repo = try Repo.open();
    defer repo.close();
    try repo.expect(&.{ "def", "ds.tooltip" }, &.{ "dvui_ds/src/ds.zig:", "= dvui_ds/src/widgets/tooltip.zig:", "pub fn tooltip(src: std.builtin.SourceLocation", "dvui_ds/ is zig-pkg/dvui_ds-" });
    try repo.expect(&.{ "def", "std.Io.Dir.openFile" }, &.{ "std/Io/Dir.zig:", "pub fn openFile(dir: Dir, io: Io, sub_path: []const u8" });
    // The browser build's own copy first, then the header it copies.
    try repo.expect(&.{ "def", "wgpu.wgpuDeviceCreateBuffer" }, &.{ "src/web/wgpu.zig:", "also in the libraries: zwgpu/include/webgpu/webgpu.h:" });
    try repo.expect(&.{ "show", "zwgpu.wgpuDeviceCreateBuffer" }, &.{ "zwgpu/include/webgpu/webgpu.h:", "WGPUBuffer wgpuDeviceCreateBuffer(WGPUDevice device, " });
    try repo.expect(&.{ "def", "wgpu.WGPUTextureFormat_RGBA8Unorm" }, &.{"webgpu/webgpu.h:"});
    try repo.expect(&.{ "def", "box2d.b2World_Step" }, &.{"box2d/include/box2d/box2d.h:"});
    try repo.expect(&.{ "def", "JPC_BodyInterface_SetLinearVelocity" }, &.{"joltc/JoltPhysicsC.h:"});
    try repo.expect(&.{ "def", "zm.mul" }, &.{"vendor/zmath/src/root.zig:"});
    // The std's generic behind two others, and dvui through the design system.
    try repo.expect(&.{ "show", "std.ArrayList.append" }, &.{ "std/array_list.zig:", "pub fn append(self: *Self, gpa: Allocator, item: T) Allocator.Error!void {" });
    const ours = try repo.ask(&.{ "def", "tooltip" });
    defer gpa.free(ours);
    const also = std.mem.indexOf(u8, ours, "also in the libraries:") orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.indexOf(u8, ours, "src/").? < also);
    try std.testing.expect(std.mem.indexOf(u8, ours, "dvui/src/") == null);
}

test "graph real tree: CI's shards find every test file of the core tier" {
    // CI runs the core tier as lists of `-Dtest-filter` words (`tools/graph
    // plan`): a test file a filter cannot find would be in no shard.
    var repo = try Repo.open();
    defer repo.close();
    const answer = try repo.ask(&.{ "plan", "--shards", "4" });
    defer gpa.free(answer);
    try expectHas(answer, "plan: everything (no changed file was given)");
    try expectHas(answer, "shard 4: ");
    if (std.mem.indexOf(u8, answer, "a filtered build cannot find") != null) {
        std.debug.print("\n{s}\n", .{answer});
        return error.TestExpectedEqual;
    }
}

test "graph real tree: a filter finds every test file only the engine's binary holds" {
    // Before a merge CI runs the ones nearest the change by their filter words (`tools/graph
    // plan --tier engine`): one a filter cannot find would be left out without a word.
    var repo = try Repo.open();
    defer repo.close();
    const answer = try repo.ask(&.{ "plan", "--tier", "engine", "--shards", "2", "--budget", "150", "--weights", "tools/test_runner/slow-tests-lavapipe.tsv" });
    defer gpa.free(answer);
    try expectHas(answer, "plan: everything (no changed file was given)");
    try expectHas(answer, "shard 2: ");
    try expectHas(answer, "left out: ");
    if (std.mem.indexOf(u8, answer, "a filtered build cannot find") != null) {
        std.debug.print("\n{s}\n", .{answer});
        return error.TestExpectedEqual;
    }
}
