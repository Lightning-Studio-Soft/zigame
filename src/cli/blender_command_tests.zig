//! `zigame blender <dir> …` on the terminal (`blender_command.zig`) over a
//! Session with the fake Blender: the words a person reads, `--json`'s shape,
//! and the exit codes.
const std = @import("std");
const args = @import("args.zig");
const blender_command = @import("blender_command.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const fixture = @import("../ops/gate23/fixture.zig");

const Session = ops_mod.Session;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("expected \"{s}\" in: {s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    project: []u8,
    bin: []u8,
    empty: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(root);
        const project = try std.fs.path.join(allocator, &.{ root, "game" });
        errdefer allocator.free(project);
        const bin = try std.fs.path.join(allocator, &.{ root, "bin" });
        errdefer allocator.free(bin);
        const empty = try std.fs.path.join(allocator, &.{ root, "empty" });
        errdefer allocator.free(empty);
        try Dir.cwd().createDirPath(io, empty);
        var made = try project_mod.Project.createWithOptions(allocator, project, "empty", "game", .{ .git = false });
        made.deinit();
        const fake = try fixture.writeFakeBlender(allocator, bin, .{});
        allocator.free(fake);
        const session = try Session.open(allocator, io, project);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.blender_host = .{ .env = .{ .path = bin, .home = root, .app_data = root, .tools_dir = root }, .synchronous_exports = true };
        return .{ .tmp = tmp, .root = root, .project = project, .bin = bin, .empty = empty, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.empty);
        allocator.free(self.bin);
        allocator.free(self.project);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn write(self: *const Fixture, relative: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.project, relative });
        defer allocator.free(path);
        if (std.fs.path.dirname(path)) |parent| try Dir.cwd().createDirPath(io, parent);
        try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    }
};

fn run(fix: *Fixture, command: blender_command.BlenderCommand, out: *std.Io.Writer.Allocating) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    return blender_command.blender(arena_state.allocator(), fix.session.ops(), command, &out.writer);
}

test "status says what was found, the add-on and the art files; --json is the tool's shape; nothing found exits 1 with the person's door" {
    var fix = try Fixture.init();
    defer fix.deinit();
    try fix.write("art/hero.blend", "BLENDER");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try expectEqual(blender_command.exit_ok, try run(&fix, .{ .action = .status }, &out));
    try expectContains(out.written(), "blender: 5.2.2 (path)");
    try expectContains(out.written(), "add-on: not installed");
    try expectContains(out.written(), "art/hero.blend -> assets/models/hero.glb (not exported yet)");

    out.clearRetainingCapacity();
    try expectEqual(blender_command.exit_ok, try run(&fix, .{ .action = .status, .json = true }, &out));
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
    defer parsed.deinit();
    try expect(parsed.value.object.get("found").?.bool);
    try expectEqual(@as(usize, 1), parsed.value.object.get("art").?.array.items.len);

    fix.session.blender_host.env.?.path = fix.empty;
    out.clearRetainingCapacity();
    try expectEqual(blender_command.exit_failure, try run(&fix, .{ .action = .status }, &out));
    try expectContains(out.written(), "blender: not found");
    try expectContains(out.written(), "/blender");
    // Where this engine pins a Blender, setup offers it; on macOS it does not.
    try expectContains(out.written(), if (@import("../blender/install.zig").hostPin() != null)
        "setup would install Blender 5.2.2"
    else
        "this engine pins no Blender for this platform");
}

test "run needs --file, prints the script's answer and the mode; render and export print their files; check prints the numbers and the findings" {
    var fix = try Fixture.init();
    defer fix.deinit();
    try fix.write("art/hero.blend", "BLENDER");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try expectEqual(blender_command.exit_failure, try run(&fix, .{ .action = .run, .script = "pass" }, &out));
    try expectContains(out.written(), "--file");

    out.clearRetainingCapacity();
    try expectEqual(blender_command.exit_ok, try run(&fix, .{ .action = .run, .script = "zigame.result(zigame.params)", .file = "art/hero.blend", .params = "{\"n\": 7}" }, &out));
    try expectContains(out.written(), "\"n\": 7");
    try expectContains(out.written(), "ok: script on art/hero.blend (background");

    out.clearRetainingCapacity();
    try expectEqual(blender_command.exit_ok, try run(&fix, .{ .action = .render, .file = "art/hero.blend", .views = "front, top" }, &out));
    try expectContains(out.written(), ".zigame/blender/renders/hero/front.png");
    try expectContains(out.written(), ".zigame/blender/renders/hero/top.png");
    try expectContains(out.written(), "ok: 2 pictures");

    out.clearRetainingCapacity();
    try expectEqual(blender_command.exit_ok, try run(&fix, .{ .action = .@"export", .file = "art/hero.blend" }, &out));
    try expectContains(out.written(), "assets/models/hero.glb: ");
    try expectContains(out.written(), "1 primitive");

    out.clearRetainingCapacity();
    try expectEqual(blender_command.exit_ok, try run(&fix, .{ .action = .check, .check = .rig, .file = "art/hero.blend" }, &out));
    try expectContains(out.written(), "\"max_influences\": 4");
    try expectContains(out.written(), "rendered .zigame/blender/checks/hero/rig/arms_up.png");
    try expectContains(out.written(), "rig check: ok");

    // A file that is not there: the refusal, exit 1.
    out.clearRetainingCapacity();
    try expectEqual(blender_command.exit_failure, try run(&fix, .{ .action = .check, .check = .mesh, .file = "art/nobody.blend" }, &out));
    try expectContains(out.written(), "zigame: art/nobody.blend is not there");
}

test "the command line parses every blender action and refuses the rest" {
    const status = try args.parse(&.{ "blender", "game", "status", "--json" });
    try expectEqual(args.Command.blender, status.command);
    try expectEqual(args.BlenderAction.status, status.blender_action.?);
    try expect(status.json);
    const run_words = try args.parse(&.{ "blender", "game", "run", "build.py", "--file", "art/hero.blend", "--stage", "character", "--params", "{\"height\":1.8}", "--background" });
    try expectEqual(args.BlenderAction.run, run_words.blender_action.?);
    try std.testing.expectEqualStrings("build.py", run_words.rest()[0]);
    try std.testing.expectEqualStrings("art/hero.blend", run_words.file.?);
    try std.testing.expectEqualStrings("character", run_words.stage.?);
    try std.testing.expectEqualStrings("{\"height\":1.8}", run_words.params.?);
    try expect(run_words.background);
    const render = try args.parse(&.{ "blender", "game", "render", "art/hero.blend", "--views", "front,turntable", "--size", "256x256", "--object", "Hero" });
    try expectEqual(args.BlenderAction.render, render.blender_action.?);
    try std.testing.expectEqualStrings("front,turntable", render.views.?);
    try expectEqual(@as(u32, 256), render.width.?);
    try std.testing.expectEqualStrings("Hero", render.object.?);
    const exported = try args.parse(&.{ "blender", "game", "export", "art/hero.blend", "--to", "assets/x.glb" });
    try std.testing.expectEqualStrings("assets/x.glb", exported.to.?);
    const check = try args.parse(&.{ "blender", "game", "check", "animation", "art/hero.blend" });
    try expectEqual(args.BlenderCheckKind.animation, check.blender_check.?);
    try std.testing.expectEqualStrings("art/hero.blend", check.rest()[0]);
    try expectEqual(args.ParseError.UnknownBlenderAction, args.parse(&.{ "blender", "game", "dance" }));
    try expectEqual(args.ParseError.UnknownBlenderAction, args.parse(&.{ "blender", "game", "check", "colour", "art/x.blend" }));
    try expectEqual(args.ParseError.MissingArgument, args.parse(&.{ "blender", "game", "render" }));
    try expectEqual(args.ParseError.TooManyArguments, args.parse(&.{ "blender", "game", "status", "extra" }));
}

test "blender_stage: `zigame blender stage` runs a shipped stage headless and names a key it does not take; stages lists the stages and one stage's parameters" {
    var fix = try Fixture.init();
    defer fix.deinit();
    try fix.write("art/hero.blend", "BLENDER");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try expectEqual(blender_command.exit_ok, try run(&fix, .{ .action = .stage, .stage = "rock", .file = "art/hero.blend", .params = "{\"seed\": 3}" }, &out));
    try expectContains(out.written(), "ok: rock on art/hero.blend (background");

    out.clearRetainingCapacity();
    try expectEqual(blender_command.exit_failure, try run(&fix, .{ .action = .stage, .stage = "rock", .file = "art/hero.blend", .params = "{\"sede\": 3}" }, &out));
    try expectContains(out.written(), "stage rock takes no parameter \"sede\"");

    out.clearRetainingCapacity();
    try expectEqual(blender_command.exit_ok, try run(&fix, .{ .action = .stages }, &out));
    try expectContains(out.written(), "creature: ");
    out.clearRetainingCapacity();
    try expectEqual(blender_command.exit_ok, try run(&fix, .{ .action = .stages, .stage = "rock" }, &out));
    try expectContains(out.written(), "  seed (integer");
    // A stage with a table of numbers: a line a key, under its parameter.
    out.clearRetainingCapacity();
    try expectEqual(blender_command.exit_ok, try run(&fix, .{ .action = .stages, .stage = "creature" }, &out));
    try expectContains(out.written(), "\n  shape (object");
    try expectContains(out.written(), "\n    ear_length (number(>0), default fox 0.19, cat 0.1, kit 0.2): the ears\n");
    out.clearRetainingCapacity();
    try expectEqual(blender_command.exit_failure, try run(&fix, .{ .action = .stages, .stage = "rocks" }, &out));

    const staged = try args.parse(&.{ "blender", "game", "stage", "rock", "art/hero.blend", "--params", "{\"seed\":2}" });
    try expectEqual(args.BlenderAction.stage, staged.blender_action.?);
    try std.testing.expectEqualStrings("rock", staged.rest()[0]);
    try std.testing.expectEqualStrings("art/hero.blend", staged.rest()[1]);
    const listed = try args.parse(&.{ "blender", "game", "stages", "creature" });
    try expectEqual(args.BlenderAction.stages, listed.blender_action.?);
    try expectEqual(args.ParseError.MissingArgument, args.parse(&.{ "blender", "game", "stage", "rock" }));
}
