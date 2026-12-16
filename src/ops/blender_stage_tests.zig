//! **Run 6's Blender items** (docs/ASSETS.md → "A stage's parameters", "A
//! stage needs no approval; a script asks", "A script is kept", "A
//! render-only `.blend`"), with the stand-in Blender (`gate23/fixture.zig`):
//!
//! - `blender_stages` lists the stages and says one stage's parameters;
//! - a stage given a key it does not take, or a `to` outside `assets/`, is
//!   refused before Blender starts, naming what it takes;
//! - `blender_stage` runs the stage headless (no window, no script);
//! - a `blender_run` script is kept as `art/scripts/<stem>-<n>.py`, once;
//! - a `.blend` whose sidecar says `"export": false` exports nothing on
//!   save, says so in `blender_status`, and `blender_export` without `to`
//!   says why.
const std = @import("std");
const api = @import("api.zig");
const art_ops = @import("art_ops.zig");
const fixture = @import("gate23/fixture.zig");
const machines = @import("blender_background_tests.zig");
const mcp_tools = @import("../mcp/tools.zig");

const Machine = machines.Machine;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("expected \"{s}\" in: {s}\n", .{ needle, haystack });
        return error.TextMissing;
    }
}

fn readProject(machine: *const Machine, relative: []const u8) ![]u8 {
    const path = try std.fs.path.join(allocator, &.{ machine.project, relative });
    defer allocator.free(path);
    return Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20));
}

fn exists(machine: *const Machine, relative: []const u8) bool {
    const path = std.fs.path.join(allocator, &.{ machine.project, relative }) catch return false;
    defer allocator.free(path);
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn writeProject(machine: *const Machine, relative: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ machine.project, relative });
    defer allocator.free(path);
    if (std.fs.path.dirname(path)) |parent| try Dir.cwd().createDirPath(io, parent);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

test "blender_stage: blender_stages lists every stage, and one stage's parameters with types, defaults and lines" {
    var machine = try Machine.init("stages");
    defer machine.deinit();
    const ops = machine.session.ops();

    var all = try ops.blenderStages(allocator, .{});
    defer all.deinit();
    try expect(all.stages.len >= 17);
    for (all.stages) |stage| {
        try expect(stage.summary.len > 0);
        try expectEqual(@as(usize, 0), stage.params.len);
    }

    var rock = try ops.blenderStages(allocator, .{ .stage = "rock" });
    defer rock.deinit();
    try expectEqual(@as(usize, 1), rock.stages.len);
    var size_seen = false;
    for (rock.stages[0].params) |param| {
        try expect(param.about.len > 0);
        if (std.mem.eql(u8, param.name, "size")) {
            size_seen = true;
            try expectEqualStrings("number[3]", param.kind);
            try expectEqualStrings("[1.2, 1.0, 0.8]", param.default);
        }
    }
    try expect(size_seen);

    // `character` takes the parameters of the stages it runs.
    var character = try ops.blenderStages(allocator, .{ .stage = "character" });
    defer character.deinit();
    try expectEqual(@as(usize, 6), character.stages[0].runs.len);
    try expect(character.stages[0].params.len > 5);

    var nobody = try ops.blenderStages(allocator, .{ .stage = "rocks" });
    defer nobody.deinit();
    try expectContains(nobody.refused, "no pipeline stage is named rocks");
}

test "blender_stage: a key a stage does not take, or a to outside assets/, is refused before Blender starts" {
    var machine = try Machine.init("strict");
    defer machine.deinit();
    const ops = machine.session.ops();

    var misspelt = try ops.blenderRun(allocator, .{ .stage = "rock", .params_json = "{\"sede\": 4}", .file = "art/hero.blend", .background = true });
    defer misspelt.deinit();
    try expect(!misspelt.ok);
    try expectContains(misspelt.refused, "stage rock takes no parameter \"sede\"");
    try expectContains(misspelt.refused, "seed");

    var outside = try ops.blenderRun(allocator, .{ .stage = "export", .params_json = "{\"to\": \"/tmp/hero.glb\"}", .file = "art/hero.blend", .background = true });
    defer outside.deinit();
    try expect(!outside.ok);
    try expectContains(outside.refused, "assets/<name>.glb inside the project");

    var climbing = try ops.blenderRun(allocator, .{ .stage = "lods", .params_json = "{\"to\": \"assets/../../hero.glb\"}", .file = "art/hero.blend", .background = true });
    defer climbing.deinit();
    try expect(!climbing.ok);

    // None of them reached Blender.
    const calls = try fixture.blenderCalls(allocator, machine.bin);
    defer allocator.free(calls);
    try expectEqual(@as(usize, 0), std.mem.count(u8, calls, "--background"));

    // What it takes runs.
    var made = try ops.blenderRun(allocator, .{ .stage = "rock", .params_json = "{\"seed\": 4, \"name\": \"Stone\"}", .file = "art/hero.blend", .background = true });
    defer made.deinit();
    try expect(made.ok);
}

fn argumentsOf(arena: std.mem.Allocator, text: []const u8) !std.json.ObjectMap {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    return parsed.object;
}

test "blender_stage: the tool runs a shipped stage headless, and refuses a stage nobody knows" {
    var machine = try Machine.init("tool");
    defer machine.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: mcp_tools.Context = .{ .arena = arena, .io = io, .ops = machine.session.ops(), .project_dir = machine.project };

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    var problem: []const u8 = "";
    try mcp_tools.call(ctx, "blender_stage", try argumentsOf(arena, "{\"stage\": \"rock\", \"file\": \"art/hero.blend\", \"params\": {\"seed\": 2}}"), &json, &problem);
    try expectEqualStrings("", problem);
    try expectContains(out.written(), "\\\"mode\\\":\\\"background\\\"");
    try expectContains(out.written(), "\\\"stage\\\":\\\"rock\\\"");
    const calls = try fixture.blenderCalls(allocator, machine.bin);
    defer allocator.free(calls);
    try expectContains(calls, "--disable-autoexec");

    var listed: std.Io.Writer.Allocating = .init(allocator);
    defer listed.deinit();
    var listed_json: std.json.Stringify = .{ .writer = &listed.writer };
    try mcp_tools.call(ctx, "blender_stages", try argumentsOf(arena, "{\"stage\": \"tree\"}"), &listed_json, &problem);
    try expectContains(listed.written(), "sway");

    var unknown: std.Io.Writer.Allocating = .init(allocator);
    defer unknown.deinit();
    var unknown_json: std.json.Stringify = .{ .writer = &unknown.writer };
    problem = "";
    mcp_tools.call(ctx, "blender_stage", try argumentsOf(arena, "{\"stage\": \"rocks\", \"file\": \"art/hero.blend\"}"), &unknown_json, &problem) catch {};
    try expectContains(problem, "must be one of");
}

test "blender_stage: a blender_run script is kept in the project as art/scripts/<stem>-<n>.py, and the same script once" {
    var machine = try Machine.init("kept");
    defer machine.deinit();
    const ops = machine.session.ops();
    const first_script = "zigame.result(1)\n";

    var first = try ops.blenderRun(allocator, .{ .script = first_script, .file = "art/hero.blend", .background = true });
    defer first.deinit();
    try expect(first.ok);
    try expectEqualStrings("art/scripts/hero-1.py", first.script_path);
    const kept = try readProject(&machine, "art/scripts/hero-1.py");
    defer allocator.free(kept);
    try expectEqualStrings(first_script, kept);

    // The same script again: the same file.
    var again = try ops.blenderRun(allocator, .{ .script = first_script, .file = "art/hero.blend", .background = true });
    defer again.deinit();
    try expectEqualStrings("art/scripts/hero-1.py", again.script_path);

    // Another: the next number.
    var second = try ops.blenderRun(allocator, .{ .script = "zigame.result(2)\n", .file = "art/hero.blend", .background = true });
    defer second.deinit();
    try expectEqualStrings("art/scripts/hero-2.py", second.script_path);

    // A stage keeps nothing.
    var stage = try ops.blenderRun(allocator, .{ .stage = "rock", .file = "art/hero.blend", .background = true });
    defer stage.deinit();
    try expectEqualStrings("", stage.script_path);
    try expect(!exists(&machine, "art/scripts/hero-3.py"));
}

test "blender_stage: a .blend whose sidecar says export false exports nothing on save, says so, and blender_export says why" {
    var machine = try Machine.init("renderonly");
    defer machine.deinit();
    const session = machine.session;
    try writeProject(&machine, "art/menu.blend.export.json", "{\"export\": false}");
    try writeProject(&machine, "art/menu.blend", "BLENDER-v502 (a menu backdrop)");

    // Saved: the watcher leaves it alone.
    art_ops.onArtChanged(session, "art/menu.blend", .modified);
    try expect(!exists(&machine, "assets/models/menu.glb"));
    const calls = try fixture.blenderCalls(allocator, machine.bin);
    defer allocator.free(calls);
    try expectEqual(@as(usize, 0), std.mem.count(u8, calls, "menu.blend"));

    // The status says it exports nothing.
    var status = try session.ops().blenderStatus(allocator);
    defer status.deinit();
    var listed = false;
    for (status.art) |file| {
        if (!std.mem.eql(u8, file.path, "art/menu.blend")) continue;
        listed = true;
        try expect(file.render_only);
        try expectEqualStrings("", file.exports_to);
    }
    try expect(listed);

    // An export without `to` says why; with one it exports where it is told.
    var refused = try session.ops().blenderExport(allocator, .{ .file = "art/menu.blend" });
    defer refused.deinit();
    try expect(!refused.ok);
    try expectContains(refused.refused, "\"export\": false");
    var told = try session.ops().blenderExport(allocator, .{ .file = "art/menu.blend", .to = "assets/menu.glb" });
    defer told.deinit();
    try expect(told.ok);

    // A sidecar whose export is not true or false is refused as bad JSON.
    try writeProject(&machine, "art/menu.blend.export.json", "{\"export\": \"no\"}");
    var bad = try session.ops().blenderExport(allocator, .{ .file = "art/menu.blend" });
    defer bad.deinit();
    try expect(!bad.ok);
}
