//! The upgrade's comparison, its chain and its files, with fake pictures and
//! records: no engine plays here (docs/PACKAGING.md → "Upgrading a project").
const std = @import("std");
const upgrade = @import("upgrade.zig");
const migrate = @import("upgrade_migrate.zig");
const files_mod = @import("upgrade_files.zig");
const png = @import("../image/png.zig");
const Sandbox = @import("../package/update_engine_testing.zig").Sandbox;

const allocator = std.testing.allocator;
const io = std.testing.io;
const Dir = std.Io.Dir;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A flat picture of `rgb`, with `marked` pixels of the first row white.
fn writePicture(path: []const u8, rgb: [3]u8, marked: usize) !void {
    const width = 64;
    const height = 36;
    var pixels: [width * height * 4]u8 = undefined;
    var index: usize = 0;
    while (index < width * height) : (index += 1) {
        const white = index < marked;
        pixels[index * 4 ..][0..4].* = if (white) .{ 255, 255, 255, 255 } else .{ rgb[0], rgb[1], rgb[2], 255 };
    }
    const bytes = try png.encodeRgba(allocator, width, height, &pixels);
    defer allocator.free(bytes);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

fn writeText(root: []const u8, path: []const u8, text: []const u8) !void {
    const full = try std.fs.path.join(allocator, &.{ root, path });
    defer allocator.free(full);
    if (std.fs.path.dirname(full)) |parent| try Dir.cwd().createDirPath(io, parent);
    try Dir.cwd().writeFile(io, .{ .sub_path = full, .data = text });
}

fn readText(arena: std.mem.Allocator, root: []const u8, path: []const u8) ![]u8 {
    const full = try std.fs.path.join(arena, &.{ root, path });
    return Dir.cwd().readFileAlloc(io, full, arena, .limited(1 << 20));
}

test "upgrade compare: a test that passed and fails now is the worst, then a replay that diverges, then a picture, then speed" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const old_level = try std.fs.path.join(arena, &.{ sandbox.path(), "old-level.png" });
    const new_level = try std.fs.path.join(arena, &.{ sandbox.path(), "new-level.png" });
    const old_main = try std.fs.path.join(arena, &.{ sandbox.path(), "old-main.png" });
    const new_main = try std.fs.path.join(arena, &.{ sandbox.path(), "new-main.png" });
    // The level turned from grey to red; the main scene is the same but for
    // one step of colour, which the pictures' tolerance allows.
    try writePicture(old_level, .{ 128, 128, 128 }, 0);
    try writePicture(new_level, .{ 200, 40, 40 }, 0);
    try writePicture(old_main, .{ 30, 60, 90 }, 0);
    try writePicture(new_main, .{ 31, 60, 90 }, 0);

    const old: upgrade.Record = .{
        .engine = "1.0.0",
        .pictures = &.{ .{ .scene = "scenes/level.json", .path = old_level }, .{ .scene = "scenes/main.json", .path = old_main } },
        .tests = .{ .cases = &.{
            .{ .name = "jumps", .file = "tests/jump.lua", .outcome = .passed },
            .{ .name = "scores", .file = "tests/score.lua", .outcome = .passed },
        } },
        .replays = &.{.{ .name = "replays/run.replay", .frames = 4, .digests = &.{ 1, 2, 3, 4 } }},
        .bench = .{ .frames = 120, .ms_per_frame = 2.0, .peak_bytes = 100 << 20 },
    };
    const new: upgrade.Record = .{
        .engine = "1.1.0",
        .pictures = &.{ .{ .scene = "scenes/level.json", .path = new_level }, .{ .scene = "scenes/main.json", .path = new_main } },
        .tests = .{ .cases = &.{
            .{ .name = "jumps", .file = "tests/jump.lua", .outcome = .failed, .message = "expected the player above 2 m" },
            .{ .name = "scores", .file = "tests/score.lua", .outcome = .passed },
        } },
        .replays = &.{.{ .name = "replays/run.replay", .frames = 4, .digests = &.{ 1, 2, 9, 9 } }},
        .bench = .{ .frames = 120, .ms_per_frame = 3.0, .peak_bytes = 101 << 20 },
    };
    const report = try upgrade.compare(arena, io, "1.0.0", old, new, .{});
    try expect(!report.one_sided);
    try expectEqual(4, report.differences.len);
    const order = [_]upgrade.Severity{ .broken, .diverged, .looks, .slower };
    for (report.differences, order) |difference, severity| try expectEqual(severity, difference.severity);
    try expectEqualStrings("jumps", report.differences[0].name);
    try expect(std.mem.indexOf(u8, report.differences[0].what, "expected the player above 2 m") != null);
    try expectEqual(@as(?u64, 2), report.differences[1].frame);
    try expectEqualStrings("scenes/level.json", report.differences[2].name);
    try expectEqualStrings(old_level, report.differences[2].old_path);
    try expectEqualStrings(new_level, report.differences[2].new_path);
    try expectEqual(upgrade.Kind.speed, report.differences[3].kind);
    try expectEqual(2, report.compared.pictures);
    try expectEqual(2, report.compared.tests);
    try expectEqual(1, report.compared.replays);
    try expect(report.compared.bench);
}

test "upgrade compare: the same record twice has no difference at all" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const picture = try std.fs.path.join(arena, &.{ sandbox.path(), "main.png" });
    try writePicture(picture, .{ 10, 20, 30 }, 0);
    const record: upgrade.Record = .{
        .engine = "1.0.0",
        .pictures = &.{.{ .scene = "scenes/main.json", .path = picture }},
        .screens = &.{.{ .name = "hud", .widgets = &.{.{ .entity = 3, .name = "score", .x = 10, .y = 10, .width = 100, .height = 20, .text = "0" }} }},
        .tests = .{ .cases = &.{.{ .name = "a", .outcome = .passed }} },
        .replays = &.{.{ .name = "replays/a.replay", .frames = 2, .digests = &.{ 5, 6 } }},
        .bench = .{ .ms_per_frame = 1.0, .peak_bytes = 50 << 20 },
    };
    var newer = record;
    newer.engine = "1.1.0";
    const report = try upgrade.compare(arena, io, "1.0.0", record, newer, .{});
    try expectEqual(0, report.differences.len);
    try expectEqual(1, report.compared.screens);
}

test "upgrade compare: a scene the new engine cannot draw, a screen whose widget moved, more memory" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const picture = try std.fs.path.join(arena, &.{ sandbox.path(), "main.png" });
    try writePicture(picture, .{ 10, 20, 30 }, 0);
    const old: upgrade.Record = .{
        .engine = "1.0.0",
        .pictures = &.{.{ .scene = "scenes/main.json", .path = picture }},
        .screens = &.{.{ .name = "hud", .widgets = &.{
            .{ .entity = 3, .name = "score", .x = 10, .y = 10, .width = 100, .height = 20 },
            .{ .entity = 4, .name = "lives", .x = 10, .y = 40, .width = 100, .height = 20 },
        } }},
        .bench = .{ .ms_per_frame = 1.0, .peak_bytes = 100 << 20 },
    };
    const new: upgrade.Record = .{
        .engine = "1.1.0",
        .pictures = &.{.{ .scene = "scenes/main.json", .problem = "the scene did not load" }},
        .screens = &.{.{ .name = "hud", .widgets = &.{
            .{ .entity = 3, .name = "score", .x = 10, .y = 30, .width = 100, .height = 20 },
            .{ .entity = 4, .name = "lives", .x = 10, .y = 40, .width = 100, .height = 20 },
        } }},
        .bench = .{ .ms_per_frame = 1.0, .peak_bytes = 200 << 20 },
    };
    const report = try upgrade.compare(arena, io, "1.0.0", old, new, .{});
    try expectEqual(3, report.differences.len);
    try expectEqual(upgrade.Severity.broken, report.differences[0].severity);
    try expect(std.mem.indexOf(u8, report.differences[0].what, "the scene did not load") != null);
    try expectEqual(upgrade.Kind.screen, report.differences[1].kind);
    try expect(std.mem.indexOf(u8, report.differences[1].what, "score the most, by 20 px") != null);
    try expectEqual(upgrade.Kind.memory, report.differences[2].kind);
}

test "upgrade compare: one-sided, the new side's failures and a replay off its recording are still named" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const new: upgrade.Record = .{
        .engine = "1.1.0",
        .tests = .{ .cases = &.{ .{ .name = "jumps", .outcome = .failed, .message = "too low" }, .{ .name = "runs", .outcome = .passed } } },
        .replays = &.{ .{ .name = "replays/a.replay", .frames = 9, .left_recording = 7 }, .{ .name = "replays/b.replay", .frames = 9 } },
    };
    const report = try upgrade.compare(arena, io, "1.0.0", null, new, .{ .one_sided_reason = "zigame 1.0.0 is not on this computer" });
    try expect(report.one_sided);
    try expectEqualStrings("zigame 1.0.0 is not on this computer", report.one_sided_reason);
    try expectEqual(2, report.differences.len);
    try expectEqual(upgrade.Severity.broken, report.differences[0].severity);
    try expectEqual(upgrade.Severity.diverged, report.differences[1].severity);
    try expectEqual(@as(?u64, 7), report.differences[1].frame);

    var words: std.Io.Writer.Allocating = .init(arena);
    try upgrade.writeWords(&words.writer, report, 10);
    try expect(std.mem.indexOf(u8, words.written(), "One-sided: 1.0.0 did not play it") != null);
    try expect(std.mem.indexOf(u8, words.written(), "2 differences, the worst first:") != null);
}

test "upgrade compare: the files a step changed are notes, after every real difference" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const steps = [_]upgrade.Step{.{ .from = "1.0.0", .to = "1.1.0", .changed = &.{.{ .path = "project.json", .how = .modified }} }};
    const new: upgrade.Record = .{ .engine = "1.1.0", .tests = .{ .cases = &.{.{ .name = "a", .outcome = .failed }} } };
    const old: upgrade.Record = .{ .engine = "1.0.0", .tests = .{ .cases = &.{.{ .name = "a", .outcome = .passed }} } };
    const report = try upgrade.compare(arena, io, "1.0.0", old, new, .{ .steps = &steps });
    try expectEqual(2, report.differences.len);
    try expectEqual(upgrade.Severity.broken, report.differences[0].severity);
    try expectEqual(upgrade.Kind.file, report.differences[1].kind);
    try expectEqualStrings("project.json", report.differences[1].name);
    try expectEqual(1, report.real());
}

test "upgrade record: a record and a report read back as they were written" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const record: upgrade.Record = .{
        .engine = "1.0.0",
        .pictures = &.{.{ .scene = "scenes/main.json", .path = "/x/main.png" }},
        .tests = .{ .cases = &.{.{ .name = "a", .file = "tests/a.lua", .outcome = .skipped }} },
        .replays = &.{.{ .name = "replays/a.replay", .frames = 2, .digests = &.{ 0xffff_ffff_ffff_fff0, 7 }, .left_recording = 1 }},
        .bench = .{ .frames = 60, .ms_per_frame = 1.5, .peak_bytes = 12345 },
    };
    const text = try upgrade.recordJson(arena, record);
    const back = upgrade.parseRecord(arena, text).?;
    try expectEqualStrings("1.0.0", back.engine);
    try expectEqual(upgrade.Outcome.skipped, back.tests.?.cases[0].outcome);
    try expectEqual(@as(u64, 0xffff_ffff_ffff_fff0), back.replays[0].digests[0]);
    try expectEqual(@as(?u64, 1), back.replays[0].left_recording);
    try expectEqual(@as(u64, 12345), back.bench.?.peak_bytes);
    try expect(upgrade.parseRecord(arena, "{\"engine\": 3}") == null);

    const report: upgrade.Report = .{ .from = "1.0.0", .to = "1.1.0", .differences = &.{.{ .severity = .diverged, .kind = .replay, .name = "replays/a.replay", .what = "x", .frame = 4 }} };
    const report_back = upgrade.parseReport(arena, try upgrade.reportJson(arena, report)).?;
    try expectEqual(@as(?u64, 4), report_back.differences[0].frame);
}

test "upgrade chain: every release between the two, oldest first, then the new one" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const known = [_][]const u8{ "1.1.0", "1.0.0", "1.0.1", "0.9.0", "1.2.0", "1.0.1" };
    const versions = try migrate.road(arena, &known, "1.0.0", "1.2.0");
    try expectEqual(3, versions.len);
    try expectEqualStrings("1.0.1", versions[0]);
    try expectEqualStrings("1.1.0", versions[1]);
    try expectEqualStrings("1.2.0", versions[2]);
    const next = try migrate.road(arena, &.{}, "1.0.0", "1.1.0");
    try expectEqual(1, next.len);
}

var ran: std.ArrayList(u8) = .empty;

fn renameField(context: migrate.Context) migrate.Error!void {
    ran.append(allocator, 'a') catch return error.OutOfMemory;
    const path = std.fs.path.join(context.arena, &.{ context.root, "scenes", "main.json" }) catch return error.OutOfMemory;
    Dir.cwd().writeFile(context.io, .{ .sub_path = path, .data = "{\"zigame_scene\":2}\n" }) catch return error.IoFailed;
}

fn addNote(context: migrate.Context) migrate.Error!void {
    ran.append(allocator, 'b') catch return error.OutOfMemory;
    const path = std.fs.path.join(context.arena, &.{ context.root, "notes.txt" }) catch return error.OutOfMemory;
    Dir.cwd().writeFile(context.io, .{ .sub_path = path, .data = "new\n" }) catch return error.IoFailed;
}

fn sameBytes(context: migrate.Context) migrate.Error!void {
    ran.append(allocator, 'c') catch return error.OutOfMemory;
    _ = context;
}

test "upgrade chain: each step runs its migrations in order and names exactly the files that changed, and the last sets engine" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    defer ran.deinit(allocator);
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = sandbox.path();
    try writeText(root, "project.json", "{\n  \"name\": \"Demo\",\n  \"engine\": \"1.0.0\",\n  \"future_key\": [1, 2]\n}\n");
    try writeText(root, "scenes/main.json", "{\"zigame_scene\":1}\n");
    // Listed out of version order: each still runs in its own step, and a
    // step's own run in the order they are listed.
    const migrations = [_]migrate.Migration{
        .{ .to = "1.1.0", .what = "a note", .run = addNote },
        .{ .to = "1.0.1", .what = "scene format 2", .run = renameField },
        .{ .to = "1.1.0", .what = "nothing", .run = sameBytes },
    };
    const steps = try migrate.bringForward(arena, io, root, "1.0.0", &.{ "1.0.1", "1.1.0" }, &migrations);
    try expectEqualStrings("abc", ran.items);
    try expectEqual(2, steps.len);
    try expectEqualStrings("1.0.0", steps[0].from);
    try expectEqualStrings("1.0.1", steps[0].to);
    try expectEqual(1, steps[0].changed.len);
    try expectEqualStrings("scenes/main.json", steps[0].changed[0].path);
    try expectEqual(upgrade.Change.How.modified, steps[0].changed[0].how);
    try expectEqual(2, steps[1].changed.len);
    try expectEqualStrings("notes.txt", steps[1].changed[0].path);
    try expectEqual(upgrade.Change.How.added, steps[1].changed[0].how);
    try expectEqualStrings("project.json", steps[1].changed[1].path);
    try expectEqual(2, steps[1].did.len);

    const manifest = try std.json.parseFromSliceLeaky(std.json.Value, arena, try readText(arena, root, "project.json"), .{});
    try expectEqualStrings("1.1.0", manifest.object.get("engine").?.string);
    try expectEqualStrings("Demo", manifest.object.get("name").?.string);
    try expect(manifest.object.get("future_key") != null);
}

test "upgrade chain: with no migration the one step is the engine's, and names project.json" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try writeText(sandbox.path(), "project.json", "{\"name\":\"Demo\",\"engine\":\"1.0.0\"}\n");
    const steps = try migrate.bringForward(arena, io, sandbox.path(), "1.0.0", &.{"1.1.0"}, &migrate.chain);
    try expectEqual(1, steps.len);
    try expectEqual(1, steps[0].changed.len);
    try expectEqualStrings("project.json", steps[0].changed[0].path);
    try expectEqual(0, steps[0].did.len);
}

test "upgrade files: the copy leaves out the history, zigame's own folder, build output and the lanes, and says what changed" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project = try std.fs.path.join(arena, &.{ sandbox.path(), "game" });
    const copy = try std.fs.path.join(arena, &.{ sandbox.path(), "copy" });
    try writeText(project, "project.json", "{}\n");
    try writeText(project, "scenes/main.json", "{}\n");
    try writeText(project, "assets/deep/a.bin", "bytes");
    try writeText(project, ".git/HEAD", "ref\n");
    try writeText(project, ".zigame/engine/1.0.0/zigame", "big");
    try writeText(project, "zig-out/bin/x", "built");
    try writeText(project, ".claude/worktrees/lane/project.json", "{}\n");
    try writeText(project, ".claude/settings.json", "{}\n");

    const copied = try files_mod.copyTree(arena, io, project, copy);
    try expectEqual(4, copied.len);
    try expectEqualStrings(".claude/settings.json", copied[0].path);
    try expectEqualStrings("assets/deep/a.bin", copied[1].path);
    try expectEqualStrings("project.json", copied[2].path);
    try expectEqualStrings("scenes/main.json", copied[3].path);
    try expectEqualStrings("bytes", try readText(arena, copy, "assets/deep/a.bin"));
    try expect(files_mod.digestIn(copied, "project.json") != null);

    try writeText(copy, "scenes/main.json", "{\"changed\":true}\n");
    try writeText(copy, "scenes/new.json", "{}\n");
    const removed = try std.fs.path.join(arena, &.{ copy, "assets", "deep", "a.bin" });
    try Dir.cwd().deleteFile(io, removed);
    const found = try files_mod.changes(arena, copied, try files_mod.files(arena, io, copy));
    try expectEqual(3, found.len);
    try expectEqualStrings("assets/deep/a.bin", found[0].path);
    try expectEqual(upgrade.Change.How.removed, found[0].how);
    try expectEqualStrings("scenes/main.json", found[1].path);
    try expectEqual(upgrade.Change.How.modified, found[1].how);
    try expectEqualStrings("scenes/new.json", found[2].path);
    try expectEqual(upgrade.Change.How.added, found[2].how);

    try expectEqualStrings(files_mod.digestIn(copied, "project.json").?, (try files_mod.digestAt(arena, io, project, "project.json")).?);
    try expect(try files_mod.digestAt(arena, io, project, "nothing.json") == null);
}
