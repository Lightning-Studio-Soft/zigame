//! **Every kind of file 1.0.0 wrote is read today, and goes on being read when
//! its format changes** (docs/PROJECT_FORMAT.md -> "Every file's number").
//!
//! Each row is a format, a file the 1.0.0 program wrote and the format's own
//! reader. The file is read as it is. Then a change is pretended: files of
//! number 1 called one member something else, and a step brings it forward. The
//! reader must make of the file in that older shape what it makes of today's,
//! and must not without the step. So a reader that forgets to ask `formats.zig`
//! fails here, and so does a new format with no row.
//!
//! The other way round, a file with a number this zigame does not know:
//! `newer_files_tests.zig`.
const std = @import("std");
const museum = @import("museum");
const museum_paths = @import("museum_paths");
const formats = @import("../project/formats.zig");
const json_rewrite = @import("../util/json_rewrite.zig");
const ops_mod = @import("ops.zig");
const tree = @import("../package/tree.zig");
const blocking_io = @import("../util/blocking_io.zig");
const folder_walk = @import("../util/folder_walk.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const components = @import("../components/mod.zig");
const Project = @import("../project/project.zig").Project;
const manifest = @import("../project/manifest.zig");
const scene_files = @import("../project/scene_files.zig");
const prompts = @import("../project/prompts.zig");
const prefab = @import("../scene/prefab.zig");
const serialization = @import("../scene/serialization.zig");
const save = @import("../save/save.zig");
const progress_mod = @import("../save/progress.zig");
const replay = @import("../harness/replay.zig");
const bench = @import("../harness/bench.zig");
const strings = @import("../ui/strings.zig");
const credits = @import("../assets/credits.zig");
const material_file = @import("../assets/material_file.zig");
const import_settings = @import("../assets/import_settings.zig");
const states_machine = @import("../animation/states_machine.zig");
const frame_data = @import("../fighting/frame_data.zig");
const graph = @import("../procgen/graph.zig");
const wfc = @import("../procgen/wfc.zig");
const edits = @import("../procgen/edits.zig");
const recipe = @import("../sound_design/recipe.zig");
const art = @import("../blender/art.zig");
const package_json = @import("../packages/package_json.zig");
const tripo = @import("../tripo/job.zig");
const effect_format = @import("../effects/format.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Value = std.json.Value;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A format, and a file of it.
pub const Row = struct {
    which: formats.Which,
    /// Under `tests/museum/`.
    file: []const u8 = "",
    /// For a format 1.0.0 did not have: a file of its first version.
    own: []const u8 = "",
    /// The member the pretended step renames.
    member: []const u8,
    step: *const fn (arena: Allocator, file: *Value) error{OutOfMemory}!void,
    /// What the format's reader makes of a file, as text.
    read: *const fn (arena: Allocator, bytes: []const u8) anyerror![]const u8,
    /// `read`'s text is what the format's own writer writes, so it says the number.
    writes: bool = true,
};

fn row(comptime which: formats.Which, comptime file: []const u8, comptime member: []const u8, read: *const fn (Allocator, []const u8) anyerror![]const u8) Row {
    return .{ .which = which, .file = file, .member = member, .step = renamed(member), .read = read };
}

/// A row whose reader has no writer to hand its answer to.
fn readOnly(comptime which: formats.Which, comptime file: []const u8, comptime member: []const u8, read: *const fn (Allocator, []const u8) anyerror![]const u8) Row {
    var made = row(which, file, member, read);
    made.writes = false;
    return made;
}

/// The step of a version that calls `was_<member>` `<member>`.
fn renamed(comptime member: []const u8) *const fn (Allocator, *Value) error{OutOfMemory}!void {
    return struct {
        fn run(arena: Allocator, file: *Value) error{OutOfMemory}!void {
            const kept = file.object.fetchOrderedRemove("was_" ++ member) orelse return;
            try file.object.put(arena, member, kept.value);
        }
    }.run;
}

const machine_file =
    \\{
    \\  "states": [{ "name": "Idle", "clip": "Stand" }, { "name": "Walk", "clip": "Walk" }],
    \\  "transitions": [{ "from": "Idle", "to": "Walk", "when": "finished" }]
    \\}
;

const effect_file =
    \\{
    \\  "length": 0.4,
    \\  "emitters": [{ "name": "sparks", "burst": 12, "life": 0.3 }]
    \\}
;

const rows = [_]Row{
    row(.project, "1.0.0/every_component/project.json", "collision", readProject),
    row(.scene, "1.0.0/every_component/scenes/main.json", "entities", readScene),
    row(.snapshot, "files/1.0.0/snapshot.json", "world", readSnapshot),
    // The list of snapshots reads the header alone.
    readOnly(.snapshot, "files/1.0.0/snapshot.json", "digest", listSnapshot),
    row(.save, "files/1.0.0/save.json", "variables", readSave),
    row(.progress, "files/1.0.0/progress.json", "levels", readProgress),
    row(.replay, "1.0.0/every_component/play.replay", "digest", readReplay),
    readOnly(.replay, "1.0.0/every_component/play.replay", "scene", readReplayHeader),
    row(.baseline, "files/1.0.0/baseline.json", "ms_per_frame", readBaseline),
    row(.strings, "1.0.0/every_component/strings.json", "museum", readStrings),
    readOnly(.prompts, "1.0.0/platformer/prompts.json", "prompts", readPrompts),
    row(.credits, "1.0.0/every_component/credits.json", "credits", readCredits),
    row(.material, "1.0.0/sandbox3d/assets/materials/glass.json", "roughness", readMaterial),
    // 1.0.0 had no state machines.
    .{ .which = .machine, .own = machine_file, .member = "states", .step = renamed("states"), .read = readMachine },
    readOnly(.moves, "1.0.0/every_component/assets/fighters/juniper.moves.json", "health", readMoves),
    readOnly(.moves, "1.0.0/every_component/assets/fighters/juniper.moves.json", "meter_max", readUnknownMoves),
    readOnly(.generator, "1.0.0/every_component/assets/seedworld.gen.json", "caves", readGenerator),
    readOnly(.tiles, "1.0.0/every_component/assets/ruins.wfc.json", "tile_size", readTiles),
    row(.edits, "1.0.0/every_component/assets/planet.edits.json", "edits", readEdits),
    row(.recipe, "1.0.0/every_component/assets/sounds/blip.wav.recipe.json", "params", readRecipe),
    row(.import_settings, "files/1.0.0/model.gltf.import.json", "scale", readImportSettings),
    readOnly(.art_export, "1.0.0/swarmfall/art/swarmling.blend.export.json", "to", readArtExport),
    row(.package, "1.0.0/platformer/packages/coins/package.json", "description", readPackage),
    row(.tripo_job, "files/1.0.0/tripo_job.json", "task_id", readTripoJob),
    row(.tripo_budget, "files/1.0.0/tripo_budget.json", "credits", readTripoBudget),
    // Nor effects.
    .{ .which = .effect, .own = effect_file, .member = "emitters", .step = renamed("emitters"), .read = readEffect },
};

// ─── Each format's reader, and its writer where it has one ─────────────────

fn readProject(arena: Allocator, bytes: []const u8) ![]const u8 {
    const parsed = try manifest.parse(arena, bytes);
    return manifest.encode(arena, parsed.value);
}

fn readScene(arena: Allocator, bytes: []const u8) ![]const u8 {
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    // The scene's prefabs are 1.0.0's too.
    var project = try Project.openWith(allocator, try museumPath(arena, "1.0.0/every_component"), .{ .side_files = false });
    defer project.deinit();
    var library = scene_files.projectLibrary(allocator, &project, &registry);
    defer library.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    var diag = serialization.Diag{};
    try prefab.loadText(&library, &world, bytes, &diag, null);
    return prefab.writeDocument(arena, &library, &world, null);
}

/// A game with nothing in it, open in a folder of its own.
pub const Open = struct {
    tmp: std.testing.TmpDir,
    session: *Session,

    pub fn start(arena: Allocator) !Open {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = try std.fs.path.join(arena, &.{ buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)], "empty" });
        _ = try tree.copyDir(allocator, std.testing.io, try museumPath(arena, "1.0.0/empty"), root);
        return .{ .tmp = tmp, .session = try Session.open(allocator, blocking_io.io(), root) };
    }

    pub fn close(self: *Open) void {
        self.session.deinit();
        self.tmp.cleanup();
    }
};

fn readSnapshot(arena: Allocator, bytes: []const u8) ![]const u8 {
    var open = try Open.start(arena);
    defer open.close();
    try open.session.project.writeFile("snapshots/old.json", bytes);
    try open.session.ops().loadSnapshot("old");
    try open.session.ops().snapshot(.{ .name = "new" });
    return open.session.project.readFile(arena, "snapshots/new.json", serialization.max_scene_bytes);
}

fn listSnapshot(arena: Allocator, bytes: []const u8) ![]const u8 {
    var open = try Open.start(arena);
    defer open.close();
    try open.session.project.writeFile("snapshots/old.json", bytes);
    const list = try open.session.ops().listSnapshots(allocator);
    defer Session.freeSnapshotSummaries(allocator, list);
    try expectEqual(@as(usize, 1), list.len);
    if (list[0].reason.len > 0) return error.NotRead;
    return std.fmt.allocPrint(arena, "{s} {d} {x}", .{ list[0].scene, list[0].frame, list[0].digest });
}

fn readSave(arena: Allocator, bytes: []const u8) ![]const u8 {
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = World.init(allocator);
    defer world.deinit();
    // The variables land on the entity that holds the game's.
    try world.setComponent(try world.createNamedEntity("Game"), components.Variables, .{});
    var extras: save.RestoredExtras = .{ .allocator = allocator };
    defer extras.deinit();
    const applied = try save.readWith(allocator, &world, &registry, bytes, &extras);
    return save.writeWith(arena, &world, &registry, .{
        .scene = try arena.dupe(u8, applied.scene()),
        .playtime = applied.playtime,
    }, .{ .script_states_json = extras.script_states_json, .procgen = extras.procgen, .crowds_b64 = extras.crowds_b64 });
}

fn readProgress(arena: Allocator, bytes: []const u8) ![]const u8 {
    const made = try progress_mod.parse(arena, bytes);
    return progress_mod.write(arena, &made);
}

fn readReplay(arena: Allocator, bytes: []const u8) ![]const u8 {
    const made = try replay.parse(arena, bytes);
    var out: std.Io.Writer.Allocating = .init(arena);
    try made.writeTo(&out.writer);
    return out.written();
}

fn readReplayHeader(arena: Allocator, bytes: []const u8) ![]const u8 {
    const made = try replay.parseHeader(arena, bytes);
    return std.fmt.allocPrint(arena, "{s} {s} {d}", .{ made.header.project, made.header.scene, made.header.seed });
}

fn readBaseline(arena: Allocator, bytes: []const u8) ![]const u8 {
    return bench.encodeBaseline(arena, try bench.parseBaseline(arena, bytes));
}

fn readStrings(arena: Allocator, bytes: []const u8) ![]const u8 {
    const table = try strings.fromJson(arena, bytes);
    var out: std.Io.Writer.Allocating = .init(arena);
    try strings.writeJson(&table, &out.writer);
    return out.written();
}

fn readPrompts(arena: Allocator, bytes: []const u8) ![]const u8 {
    const list = try prompts.parse(allocator, bytes);
    if (list.count == 0) return error.NoPrompts;
    // `check` reads the file by itself.
    var problems: [4]prompts.Problem = undefined;
    if (try prompts.diagnose(allocator, bytes, &problems) != 0) return error.ProblemFound;
    var out: std.ArrayList(u8) = .empty;
    for (0..list.count) |index| try out.print(arena, "{s}\n", .{list.get(index)});
    return out.items;
}

fn readCredits(arena: Allocator, bytes: []const u8) ![]const u8 {
    var diag: credits.Diag = .{};
    const made = try credits.parse(arena, bytes, &diag);
    return made.encode(arena);
}

fn readMaterial(arena: Allocator, bytes: []const u8) ![]const u8 {
    var diag: material_file.Diag = .{};
    return material_file.encode(arena, try material_file.parse(allocator, bytes, &diag));
}

fn readMachine(arena: Allocator, bytes: []const u8) ![]const u8 {
    var diag: states_machine.Diag = .{};
    const machine = try arena.create(states_machine.Machine);
    machine.* = .{};
    try states_machine.parse(allocator, bytes, machine, &diag);
    return states_machine.encode(arena, machine);
}

fn readMoves(arena: Allocator, bytes: []const u8) ![]const u8 {
    var diagnostic: frame_data.Diagnostic = .{};
    const moves = try frame_data.parse(arena, bytes, &diagnostic);
    return std.fmt.allocPrint(arena, "{s} {d} {d} {d}", .{ moves.name, moves.health, moves.meter_max, moves.moves.len });
}

fn readUnknownMoves(arena: Allocator, bytes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try frame_data.unknownKeys(arena, bytes)) |key| try out.print(arena, "{s}.{s}\n", .{ key.path, key.key });
    // It says nothing of a file it does not read; the fighter's reader does.
    var diagnostic: frame_data.Diagnostic = .{};
    _ = try frame_data.parse(arena, bytes, &diagnostic);
    return out.items;
}

fn readGenerator(arena: Allocator, bytes: []const u8) ![]const u8 {
    const made = try graph.Graph.parse(arena, bytes);
    return std.json.Stringify.valueAlloc(arena, .{ .nodes = made.nodes, .surface = made.surface, .caves = made.caves, .biome = made.biome, .scatter = made.scatter_count }, .{});
}

fn readTiles(arena: Allocator, bytes: []const u8) ![]const u8 {
    const made = try wfc.TileSet.parse(bytes, arena);
    return std.fmt.allocPrint(arena, "{d} {d} {d} {d}x{d} {d}", .{ made.tile_count, made.variant_count, made.socket_count, made.width, made.height, made.tile_size });
}

fn readEdits(arena: Allocator, bytes: []const u8) ![]const u8 {
    var log = edits.EditLog.init(arena);
    try log.loadJson(bytes);
    return log.toJson(arena);
}

fn readRecipe(arena: Allocator, bytes: []const u8) ![]const u8 {
    var diag: recipe.Diag = .{};
    return recipe.write(arena, try recipe.parse(arena, bytes, &diag));
}

fn readImportSettings(arena: Allocator, bytes: []const u8) ![]const u8 {
    var diag: import_settings.Diag = .{};
    return try import_settings.encode(arena, try import_settings.parse(arena, bytes, &diag)) orelse error.NothingSaid;
}

fn readArtExport(arena: Allocator, bytes: []const u8) ![]const u8 {
    const mapping = try art.readSidecar(arena, bytes, "art/swarmling.blend");
    return std.fmt.allocPrint(arena, "{s} \"{s}\" {}", .{ mapping.to, mapping.object, mapping.exports });
}

fn readPackage(arena: Allocator, bytes: []const u8) ![]const u8 {
    return switch (try package_json.parse(arena, bytes)) {
        .ok => |parsed| package_json.render(arena, parsed.info),
        .refused => error.Refused,
    };
}

fn readTripoJob(arena: Allocator, bytes: []const u8) ![]const u8 {
    return tripo.render(arena, try tripo.parse(arena, bytes));
}

fn readTripoBudget(arena: Allocator, bytes: []const u8) ![]const u8 {
    return switch (try tripo.readBudget(arena, bytes)) {
        .credits => |named| tripo.renderBudget(arena, named),
        .unread => error.NotRead,
    };
}

fn readEffect(arena: Allocator, bytes: []const u8) ![]const u8 {
    var diag: effect_format.Diag = .{};
    return effect_format.stringify(arena, try effect_format.parse(arena, bytes, &diag));
}

// ─── The files ─────────────────────────────────────────────────────────────

fn museumPath(arena: Allocator, relative: []const u8) ![]const u8 {
    return std.fs.path.join(arena, &.{ std.fs.path.dirname(museum_paths.games_file).?, relative });
}

/// The first row of `which`.
pub fn rowOf(which: formats.Which) *const Row {
    for (&rows) |*one| {
        if (one.which == which) return one;
    }
    unreachable;
}

/// The file 1.0.0 wrote.
pub fn fileOf(arena: Allocator, one: *const Row) ![]const u8 {
    if (one.own.len != 0) return one.own;
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, try museumPath(arena, one.file), arena, .limited(serialization.max_scene_bytes));
}

/// `bytes` with the row's member called `was_<member>`, on every line of a replay.
fn olderShape(arena: Allocator, one: *const Row, bytes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, bytes, if (one.which == .replay) '\n' else 0);
    var changed = false;
    while (lines.next()) |line| {
        if (out.items.len != 0) try out.append(arena, '\n');
        const from = keyIn(arena, line, one.member) orelse {
            try out.appendSlice(arena, line);
            continue;
        };
        changed = true;
        try out.print(arena, "{s}\"was_{s}\"{s}", .{ line[0..from], one.member, line[from + one.member.len + 2 ..] });
    }
    try expect(changed);
    return out.items;
}

/// Where the object `text` says its member `key`.
fn keyIn(arena: Allocator, text: []const u8, key: []const u8) ?usize {
    const root = (json_rewrite.read(arena, text) catch return null) orelse return null;
    if (root.what != .object) return null;
    for (root.what.object) |member| {
        if (std.mem.eql(u8, member.key, key)) return member.start;
    }
    return null;
}

/// `bytes` with its format's number as `number`.
pub fn numbered(arena: Allocator, one: *const Row, bytes: []const u8, number: i64) ![]const u8 {
    const first = if (one.which == .replay) std.mem.indexOfScalar(u8, bytes, '\n').? else bytes.len;
    var file = try std.json.parseFromSliceLeaky(Value, arena, bytes[0..first], .{ .parse_numbers = false });
    try file.object.put(arena, formats.formatOf(one.which).member, .{ .integer = number });
    return std.fmt.allocPrint(arena, "{f}{s}", .{ std.json.fmt(file, .{}), bytes[first..] });
}

/// Print what is wrong with a row and count it.
pub fn wrong(one: *const Row, comptime what: []const u8, args: anytype) usize {
    std.debug.print("{t} ({s}): " ++ what ++ "\n", .{ one.which, one.member } ++ args);
    return 1;
}

test "old_files: every format has a row" {
    for (std.enums.values(formats.Which)) |which| {
        const found = for (rows) |one| {
            if (one.which == which) break true;
        } else false;
        if (!found) std.debug.print("{t} has no file of an older zigame in this table\n", .{which});
        try expect(found);
    }
}

test "old_files: each kept file is the one that was frozen, and every one is listed" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bad: usize = 0;
    for (museum.files) |file| {
        const path = try std.fmt.allocPrint(arena, "files/{s}/{s}", .{ file.version, file.name });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try museumPath(arena, path), arena, .limited(serialization.max_scene_bytes));
        const hash = std.hash.Wyhash.hash(0, bytes);
        if (hash == file.hash) continue;
        std.debug.print("tests/museum/{s} is not what was frozen: its hash is 0x{x:0>16}\n", .{ path, hash });
        bad += 1;
    }
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, try museumPath(arena, "files"), .{ .iterate = true });
    defer dir.close(std.testing.io);
    var walker = try dir.walk(arena);
    defer folder_walk.end(&walker, std.testing.io);
    var on_disk: usize = 0;
    while (try walker.next(std.testing.io)) |entry| on_disk += @intFromBool(entry.kind == .file);
    try expectEqual(museum.files.len, on_disk);
    try expectEqual(@as(usize, 0), bad);
}

test "old_files: each reader reads the file 1.0.0 wrote, and the same file in an older shape" {
    var bad: usize = 0;
    for (&rows) |*one| {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const written = try fileOf(arena, one);
        const older = try olderShape(arena, one, written);
        const plain = one.read(arena, written) catch |err| {
            bad += wrong(one, "the file as it was written is refused: {t}", .{err});
            continue;
        };
        // Without the step the older file is another file, or none.
        if (one.read(arena, older)) |made| {
            if (std.mem.eql(u8, made, plain)) bad += wrong(one, "the member it renames is not one the reader reads", .{});
        } else |_| {}

        const step = [_]formats.Step{.{ .which = one.which, .since = "9.0.0", .what = "a member has another name", .run = one.step }};
        const before = formats.pretend(&step);
        defer _ = formats.pretend(before);
        const today = try one.read(arena, written);
        const brought = one.read(arena, older) catch |err| {
            bad += wrong(one, "the file in its older shape is refused: {t}", .{err});
            continue;
        };
        if (!std.mem.eql(u8, today, brought)) {
            bad += wrong(one, "the file in its older shape reads as something else", .{});
            expectEqualStrings(today, brought) catch {};
        }
        if (!one.writes) continue;
        // The writer says the new number, and reads what it wrote.
        const first_line = if (one.which == .replay) brought[0..std.mem.indexOfScalar(u8, brought, '\n').?] else brought;
        const file = try std.json.parseFromSliceLeaky(Value, arena, first_line, .{});
        const pretended = formats.released(one.which) + 1;
        if ((formats.numberIn(one.which, file) catch 0) != pretended) bad += wrong(one, "its writer does not say number {d}: {s}", .{ pretended, brought[0..@min(80, brought.len)] });
        if (!std.mem.eql(u8, brought, try one.read(arena, brought))) bad += wrong(one, "what it writes at number {d} reads as something else", .{pretended});
    }
    try expectEqual(@as(usize, 0), bad);
}

test "old_files: no reader takes a newer zigame's file for its own" {
    var bad: usize = 0;
    for (&rows) |*one| {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const newer = try numbered(arena, one, try fileOf(arena, one), 99);
        // With two comments too: a reader that leaves out the keys it does not
        // know reads such a file.
        for ([_][]const u8{ newer, try std.fmt.allocPrint(arena, "{{\"//\": \"a\", \"//\": \"b\", {s}", .{newer[1..]}) }) |bytes| {
            if (one.read(arena, bytes)) |_| {
                bad += wrong(one, "a file of number 99 is read: {s}", .{bytes[0..@min(bytes.len, 80)]});
            } else |_| {}
        }
    }
    try expectEqual(@as(usize, 0), bad);
}
