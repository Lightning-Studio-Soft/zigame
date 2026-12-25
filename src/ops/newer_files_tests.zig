//! **What this zigame does with a file a newer one wrote**
//! (docs/PROJECT_FORMAT.md -> "Every file's number"), for every format in the
//! table of `project/formats.zig`. Whoever opens it is told so with both
//! numbers, `zigame check` names it, and whoever writes there leaves it as it
//! is. A format with no row fails here.
//!
//! The files are the ones `old_files_tests.zig` keeps, with the number 99.
const std = @import("std");
const formats = @import("../project/formats.zig");
const old_files = @import("old_files_tests.zig");
const ops_mod = @import("ops.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const language_ops = @import("language_ops.zig");
const tripo_ops = @import("tripo_ops.zig");
const log = @import("../util/log.zig");
const manifest = @import("../project/manifest.zig");
const prompts = @import("../project/prompts.zig");
const credits = @import("../assets/credits.zig");
const material_file = @import("../assets/material_file.zig");
const import_settings = @import("../assets/import_settings.zig");
const states_machine = @import("../animation/states_machine.zig");
const frame_data = @import("../fighting/frame_data.zig");
const graph = @import("../procgen/graph.zig");
const wfc = @import("../procgen/wfc.zig");
const recipe = @import("../sound_design/recipe.zig");
const package_json = @import("../packages/package_json.zig");
const effect_format = @import("../effects/format.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Where a format's file stands in a game, who reads it and who writes it.
const Place = struct {
    which: formats.Which,
    path: []const u8,
    /// What somebody is told who opens it, or finds it in a list.
    tell: *const fn (arena: Allocator, session: *Session, path: []const u8) anyerror![]const u8,
    /// A second door to it.
    also: ?*const fn (arena: Allocator, session: *Session, path: []const u8) anyerror![]const u8 = null,
    /// Nothing in zigame writes one by itself: whoever comes to goes through
    /// the project's door.
    write: *const fn (session: *Session, path: []const u8) anyerror!void = throughTheDoor,
    /// The file, where the row's own needs more of its game.
    own: []const u8 = "",
};

const empty_scene = "{\"zigame_scene\": 1, \"entities\": []}";

const places = [_]Place{
    .{ .which = .project, .path = "project.json", .tell = diagnoseProject, .write = nameTheAuthor },
    .{ .which = .scene, .path = "scenes/main.json", .tell = loadScene, .write = saveTheScene, .own = empty_scene },
    .{ .which = .scene, .path = "prefabs/kept.json", .tell = loadScene, .own = empty_scene },
    .{ .which = .scene, .path = "ui/kept.json", .tell = loadScene, .own = empty_scene },
    .{ .which = .snapshot, .path = "snapshots/kept.json", .tell = loadSnapshot, .also = listSnapshot, .write = takeASnapshot },
    .{ .which = .save, .path = "saves/kept.json", .tell = loadGame, .also = listSave, .write = saveTheGame },
    .{ .which = .progress, .path = "saves/progress.json", .tell = playOn, .write = chooseFullscreen },
    .{ .which = .replay, .path = "replays/kept.replay", .tell = playReplay, .also = listReplay },
    .{ .which = .baseline, .path = "bench/baseline.json", .tell = compare, .write = writeABaseline },
    .{ .which = .baseline, .path = "bench/baseline.json", .tell = compare, .write = writeABaselineByCommand },
    .{ .which = .strings, .path = "strings.json", .tell = openAgain, .also = refuseALine, .write = setALine },
    .{ .which = .strings, .path = "strings.de.json", .tell = speakGerman, .also = refuseAGermanLine, .write = setAGermanLine },
    .{ .which = .prompts, .path = "prompts.json", .tell = diagnosePrompts },
    .{ .which = .credits, .path = "credits.json", .tell = parsed(credits.Diag, credits.parse), .write = creditSomebody },
    .{ .which = .material, .path = "assets/kept.json", .tell = parsed(material_file.Diag, material_file.parse) },
    .{ .which = .machine, .path = "assets/kept.states.json", .tell = readMachine },
    .{ .which = .moves, .path = "assets/kept.moves.json", .tell = readMoves },
    .{ .which = .generator, .path = "assets/kept.gen.json", .tell = readGraph },
    .{ .which = .tiles, .path = "assets/kept.wfc.json", .tell = readTiles },
    .{ .which = .edits, .path = "assets/kept.edits.json", .tell = openTerrain },
    .{ .which = .recipe, .path = "assets/kept.wav.recipe.json", .tell = parsed(recipe.Diag, recipe.parse), .also = makeOver, .write = makeASound },
    .{ .which = .import_settings, .path = "assets/kept.glb.import.json", .tell = parsed(import_settings.Diag, import_settings.parse), .write = setTheScale },
    .{ .which = .art_export, .path = "art/kept.blend.export.json", .tell = exportModel },
    .{ .which = .package, .path = "packages/kept/package.json", .tell = readPackage },
    .{ .which = .tripo_job, .path = "art/tripo/kept/job.json", .tell = pollJob, .also = listJobs, .write = recordAJob },
    .{ .which = .tripo_budget, .path = "art/tripo/budget.json", .tell = listJobs, .write = setABudget },
    .{ .which = .effect, .path = "effects/kept.effect.json", .tell = parsed(effect_format.Diag, effect_format.parse), .also = showEffect, .write = makeAnEffect },
};

// ─── Who writes it ─────────────────────────────────────────────────────────

fn throughTheDoor(session: *Session, path: []const u8) !void {
    try session.project.writeFile(path, "{}");
}

fn nameTheAuthor(session: *Session, path: []const u8) !void {
    _ = path;
    try session.project.setManifestKey(allocator, "author", "\"Ada\"");
}

fn saveTheScene(session: *Session, path: []const u8) !void {
    try session.ops().saveScene(path);
}

fn takeASnapshot(session: *Session, path: []const u8) !void {
    try session.ops().snapshot(.{ .name = std.fs.path.stem(path) });
}

fn saveTheGame(session: *Session, path: []const u8) !void {
    try session.ops().saveGame(.{ .slot = std.fs.path.stem(path) });
}

fn chooseFullscreen(session: *Session, path: []const u8) !void {
    _ = path;
    gameflow_ops.setFullscreen(session, true);
}

fn writeABaseline(session: *Session, path: []const u8) !void {
    _ = path;
    const result = try session.ops().bench(allocator, .{ .frames = 2, .write_baseline = true });
    defer Session.freeBenchResult(allocator, result);
}

/// `zigame bench <dir> --write-baseline`, which takes a path outside the
/// project too.
fn writeABaselineByCommand(session: *Session, path: []const u8) !void {
    _ = path;
    const result = try session.ops().bench(allocator, .{ .frames = 2, .write_baseline = true, .allow_outside_project = true });
    defer Session.freeBenchResult(allocator, result);
}

fn setALine(session: *Session, path: []const u8) !void {
    _ = path;
    try session.ops().setString(.{ .key = "kept", .value = "Kept" });
}

fn setAGermanLine(session: *Session, path: []const u8) !void {
    _ = path;
    try session.ops().setString(.{ .key = "kept", .value = "Behalten", .language = "de" });
}

fn creditSomebody(session: *Session, path: []const u8) !void {
    _ = path;
    var diag: credits.Diag = .{};
    var list = try credits.parse(allocator, "{\"credits\": [{\"path\": \"assets/a.wav\", \"title\": \"A\", \"author\": \"Ada\", \"license\": \"CC0-1.0\"}]}", &diag);
    defer list.deinit();
    try credits.write(allocator, &session.project, &list);
}

fn makeASound(session: *Session, path: []const u8) !void {
    const wav = path[0 .. path.len - recipe.suffix.len];
    try session.project.writeFile(wav, "RIFF");
    var made = try session.ops().makeSound(allocator, .{ .preset = "coin", .path = wav, .checkpoint = false });
    defer made.deinit();
    if (made.recipe.len == 0) return error.NoRecipe;
}

fn setTheScale(session: *Session, path: []const u8) !void {
    try import_settings.write(allocator, &session.project, path[0 .. path.len - ".import.json".len], .{ .scale = 3 });
}

fn recordAJob(session: *Session, path: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    if (try tripo_ops.writeOrSay(session, arena.allocator(), path, "{}")) |_| return error.NotWritten;
}

fn makeAnEffect(session: *Session, path: []const u8) !void {
    _ = path;
    const made = try session.ops().makeEffect(allocator, .{ .name = "kept", .like = "hit", .replace = true, .strip = false, .checkpoint = false });
    defer made.deinit();
}

fn setABudget(session: *Session, path: []const u8) !void {
    _ = path;
    try tripo_ops.setBudget(session, 7);
}

// ─── What somebody is told ─────────────────────────────────────────────────

fn textOf(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, try session.project.resolve(arena, path), arena, .unlimited);
}

/// The last line the log was given, by a call that says nothing itself.
fn logged(arena: Allocator) ![]const u8 {
    return arena.dupe(u8, log.last.take(try arena.alloc(u8, 1024)));
}

/// A reader that hands back what is wrong in a `Diag`.
fn parsed(comptime Diag: type, comptime parse: anytype) *const fn (Allocator, *Session, []const u8) anyerror![]const u8 {
    return struct {
        fn run(arena: Allocator, session: *Session, path: []const u8) anyerror![]const u8 {
            const diag = try arena.create(Diag);
            diag.* = .{};
            if (parse(arena, try textOf(arena, session, path), diag)) |_| return error.Taken else |_| return diag.message();
        }
    }.run;
}

fn diagnoseProject(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    return (try manifest.diagnose(arena, try textOf(arena, session, path)) orelse return error.Taken).message;
}

fn loadScene(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    if (session.ops().loadScene(path)) |_| return error.Taken else |_| return logged(arena);
}

fn loadSnapshot(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    if (session.ops().loadSnapshot(std.fs.path.stem(path))) |_| return error.Taken else |_| return logged(arena);
}

fn listSnapshot(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    _ = path;
    return (try session.ops().listSnapshots(arena))[0].reason;
}

fn loadGame(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    if (session.ops().loadGame(std.fs.path.stem(path))) |_| return error.Taken else |_| return logged(arena);
}

fn listSave(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    _ = path;
    return (try session.ops().listSaves(arena))[0].reason;
}

fn playOn(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    _ = path;
    session.gameflow.loaded = false;
    _ = gameflow_ops.progressOf(session);
    return logged(arena);
}

fn playReplay(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    if (session.ops().replay(arena, .{ .path = path })) |_| return error.Taken else |_| return logged(arena);
}

fn listReplay(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    _ = path;
    return (try session.ops().listReplays(arena))[0].reason;
}

fn compare(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    _ = path;
    if (session.ops().bench(arena, .{ .frames = 2, .compare = true })) |_| return error.Taken else |_| return logged(arena);
}

/// The strings are read when the project opens.
fn openAgain(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    _ = path;
    const again = try Session.open(allocator, std.testing.io, session.project.root);
    defer again.deinit();
    return logged(arena);
}

fn refuseALine(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    if (setALine(session, path)) |_| return error.Taken else |_| return logged(arena);
}

/// Those of another language, when somebody asks for it.
fn speakGerman(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    _ = path;
    const again = try Session.open(allocator, std.testing.io, session.project.root);
    defer again.deinit();
    if (!language_ops.choose(again, "de")) return error.NoSuchLanguage;
    return logged(arena);
}

fn refuseAGermanLine(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    if (setAGermanLine(session, path)) |_| return error.Taken else |_| return logged(arena);
}

fn diagnosePrompts(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    var problems: [2]prompts.Problem = undefined;
    if (try prompts.diagnose(arena, try textOf(arena, session, path), &problems) != 1) return error.Taken;
    return problems[0].describe(try arena.alloc(u8, 256));
}

fn readMachine(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    const machine = try arena.create(states_machine.Machine);
    machine.* = .{};
    const diag = try arena.create(states_machine.Diag);
    diag.* = .{};
    if (states_machine.parse(arena, try textOf(arena, session, path), machine, diag)) |_| return error.Taken else |_| return diag.message();
}

fn readMoves(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    const diagnostic = try arena.create(frame_data.Diagnostic);
    diagnostic.* = .{};
    if (frame_data.parse(arena, try textOf(arena, session, path), diagnostic)) |_| return error.Taken else |_| return diagnostic.messageText();
}

fn readGraph(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    const diag = try arena.create(graph.Diag);
    diag.* = .{};
    if (graph.Graph.parseDiagnosed(arena, try textOf(arena, session, path), diag)) |_| return error.Taken else |_| return diag.text();
}

fn readTiles(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    const diag = try arena.create(wfc.Diag);
    diag.* = .{};
    if (wfc.TileSet.parseDiagnosed(try textOf(arena, session, path), arena, diag)) |_| return error.Taken else |_| return diag.text();
}

/// A small planet whose edits are in the file.
fn openTerrain(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    _ = try session.ops().spawn(.{ .name = "World", .components_json = try std.fmt.allocPrint(arena, "{{\"Transform\": {{}}, \"Planet\": {{\"radius\": 40, \"max_height\": 4, \"resolution\": 8, \"detail\": 3, \"edits\": \"{s}\"}}}}", .{path}) });
    session.flushProcgen(.{ 0, 46, 0 });
    return logged(arena);
}

fn makeOver(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    const wav = path[0 .. path.len - recipe.suffix.len];
    try session.project.writeFile(wav, "RIFF");
    return (try session.ops().makeSound(arena, .{ .preset = "coin", .path = wav, .checkpoint = false })).refused;
}

fn exportModel(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    const blend = path[0 .. path.len - ".export.json".len];
    try session.project.writeFile(blend, "BLENDER-v502");
    return (try session.ops().blenderExport(arena, .{ .file = blend })).refused;
}

fn showEffect(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    _ = path;
    return (try session.ops().effects(arena, .{ .name = "kept" })).refused;
}

fn readPackage(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    const text = try textOf(arena, session, path);
    return switch (try package_json.parse(arena, text)) {
        .ok => error.Taken,
        .refused => |problem| package_json.whyNot(problem, arena, text, try arena.create([package_json.max_words]u8)),
    };
}

fn pollJob(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    _ = path;
    return (try session.ops().tripoPoll(arena, .{ .job = "kept" })).refused;
}

fn listJobs(arena: Allocator, session: *Session, path: []const u8) ![]const u8 {
    _ = path;
    return (try session.ops().tripoJobs(arena)).unread;
}

test "newer_files: somebody who opens a file of a newer zigame is told both numbers, at every door" {
    var bad: usize = 0;
    for (std.enums.values(formats.Which)) |which| {
        const one = old_files.rowOf(which);
        var said: [96]u8 = undefined;
        const numbers = try std.fmt.bufPrint(&said, "{s} is 99, and this one reads up to {d}", .{ formats.formatOf(which).member, formats.number(which) });
        for (&places) |*place| {
            if (place.which != which) continue;
            for ([_]?@TypeOf(place.tell){ place.tell, place.also }) |door| {
                const tell = door orelse continue;
                var arena_state: std.heap.ArenaAllocator = .init(allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var open = try old_files.Open.start(arena);
                defer open.close();
                try open.session.loadDefaultScene();
                try put(arena, open.session, place.path, try old_files.numbered(arena, one, try bytesOf(arena, one, place), 99));
                const told = tell(arena, open.session, place.path) catch |err| {
                    bad += old_files.wrong(one, "{s}: {t}", .{ place.path, err });
                    continue;
                };
                if (std.mem.indexOf(u8, told, numbers) == null) bad += old_files.wrong(one, "{s} says no numbers: \"{s}\"", .{ place.path, told });
            }
        }
    }
    try expectEqual(@as(usize, 0), bad);
}

test "newer_files: `zigame check` names each file of a newer zigame once, with both numbers" {
    var bad: usize = 0;
    for (&places) |*place| {
        const one = old_files.rowOf(place.which);
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var open = try old_files.Open.start(arena);
        defer open.close();
        try open.session.loadDefaultScene();
        const written = try bytesOf(arena, one, place);
        for ([_][]const u8{ written, try old_files.numbered(arena, one, written, 99) }, [_]usize{ 0, 1 }) |bytes, times| {
            try put(arena, open.session, place.path, bytes);
            const result = try open.session.ops().check(arena);
            var named: usize = 0;
            for (result.diagnostics) |found| {
                if (std.mem.indexOf(u8, found.message, "a newer zigame wrote this") == null) continue;
                if (std.mem.indexOf(u8, found.message, " is 99, and this one reads up to ") == null) continue;
                if (std.mem.eql(u8, found.path orelse "", place.path)) named += 1;
            }
            if (named != times) bad += old_files.wrong(one, "{s}: check names it {d} time(s), not {d}", .{ place.path, named, times });
        }
    }
    try expectEqual(@as(usize, 0), bad);
}

// ─── The file ──────────────────────────────────────────────────────────────

fn bytesOf(arena: Allocator, one: *const old_files.Row, place: *const Place) ![]const u8 {
    return if (place.own.len != 0) place.own else old_files.fileOf(arena, one);
}

/// The file as a person's own hands or `git pull` put it there: past every door.
fn put(arena: Allocator, session: *Session, path: []const u8, bytes: []const u8) !void {
    const absolute = try session.project.resolve(arena, path);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(absolute).?);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = absolute, .data = bytes });
}

test "newer_files: whoever writes a file leaves a newer zigame's as it is" {
    var bad: usize = 0;
    for (std.enums.values(formats.Which)) |which| {
        const one = old_files.rowOf(which);
        var count: usize = 0;
        for (&places) |*place| {
            if (place.which != which) continue;
            count += 1;
            var arena_state: std.heap.ArenaAllocator = .init(allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const written = try bytesOf(arena, one, place);
            for ([_][]const u8{ written, try old_files.numbered(arena, one, written, 99) }, [_]bool{ false, true }) |bytes, newer| {
                var open = try old_files.Open.start(arena);
                defer open.close();
                try open.session.loadDefaultScene();
                try put(arena, open.session, place.path, bytes);
                const answer = place.write(open.session, place.path);
                const same = std.mem.eql(u8, bytes, try textOf(arena, open.session, place.path));
                if (newer and !same) bad += old_files.wrong(one, "{s} of a newer zigame was written over", .{place.path});
                if (!newer and same) bad += old_files.wrong(one, "nothing wrote {s} ({any}): the row tests nothing", .{ place.path, answer });
            }
        }
        if (count == 0) bad += old_files.wrong(one, "no row says where its file stands and who writes it", .{});
    }
    try expectEqual(@as(usize, 0), bad);
}

test "newer_files: a script hears that its slot holds a newer zigame's save, and goes on" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var open = try old_files.Open.start(arena_state.allocator());
    defer open.close();
    const session = open.session;
    try session.project.writeFile("saves/kept.json", "{\"zigame_save\": 2}");
    try session.project.writeFile("scripts/keep.lua",
        \\function on_start(self)
        \\  local kept, why = zigame.save.write("kept")
        \\  if kept == false and why:find("a newer version wrote the save in this slot", 1, true) then zigame.save.write("heard") end
        \\end
    );
    try session.loadDefaultScene();
    _ = try session.ops().spawn(.{ .name = "Keeper", .components_json = "{\"Transform\": {}, \"Script\": {\"path\": \"scripts/keep.lua\"}}" });
    try session.ops().setPlayState(.playing);
    try session.ops().step(1);
    try expect(session.project.exists("saves/heard.json"));
}
