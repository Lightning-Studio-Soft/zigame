//! **The Phase 12 gate, as a test.** (docs/TESTING.md)
//!
//! The gate reads: *a two-level game — a player prefab instanced in both
//! levels with one override, a door trigger that loads level two additively
//! behind a fade, the window title and gravity changed from `/settings`, a sky
//! with reflections on a metal crate — and every change is a plain file the
//! agent reads back correctly in `check`.*
//!
//! Every clause is a **step** below, driven through `ops` — the door the
//! sheets, the drawer, the CLI and the agent all take — on a real,
//! git-backed project made from the **platformer** template, and every step
//! answers from the plain files (on disk AND as committed), from `check`'s
//! output and from `git`. Nothing is asserted from a return value alone.
//!
//! **Written first (2026-09-24), while three other streams were still
//! building the parts it needs.** Prefabs, additive scenes with their
//! `/scenes` sheet and the `Environment` component did not exist,
//! so each step that needs one of them `SkipZigTest`s BY NAME, after a comment
//! that says exactly what it will assert, in files and numbers. The coordinator
//! hands each finished stream its step to fill in. Everything that exists
//! today runs for real: the second level as its own file, the door that fades
//! into it (not yet additively), the window title and gravity through the
//! settings ops (the editor half, `src/editor/gate12_tests.zig`, types them
//! into `/settings` with a real mouse and keys), the metal crate, the tag
//! colour (Phase 12's "Tags and layers in the tree"), one `edit:` checkpoint
//! per change, a second session reading everything back through `check`, the
//! mutation checks and three byte-identical runs.
//!
//! The first run did not compile — `api.Ops has no member named
//! 'setTagColor'` — which is what a gate written first looks like.
//!
//! **Step 5b (environment) filled in 2026-09-24** by the environment
//! stream against its real doors (`set_component`, `set_environment`,
//! `check`, `schema`); the two readings it needed are stated in the step. The
//! sky is also part of the whole gate now (steps 7 and 9), and step 8 breaks
//! it by hand (an HDRI that is not there). Fail-first: against the check that
//! named only the drawing Environment, 5b failed on "naming both entities".
//!
//! **Steps 2 and 2b (prefabs) filled in 2026-09-24** by the prefabs
//! stream against its real doors, as written: nothing in their expectations
//! needed changing. Mutation: saving a scene through the plain serializer
//! (instances written out in full) fails both — step 2 with `NotAnInstance`
//! on level one's Player, 2b on the byte-identical scene files.
//!
//! **Step 3b is filled in** (the scenes stream): the door set to
//! additive, played through its fade, both levels loaded and play still on,
//! `list_scenes`, level one's file byte-identical with level two loaded, the
//! unload, and a door to a missing file as a `check` error — every
//! expectation as its comment wrote it. Run with an additive `SceneLoader`
//! mapped to a replace, it failed on its first look for the door after the
//! fade.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const blocking_io = @import("../util/blocking_io.zig");
const manifest_mod = @import("../project/manifest.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Frames per stepped second (the fixed step every `step` op uses).
const fps: u32 = 60;

/// The two levels. Level one is the template's own scene, so the game a person
/// starts from IS level one; level two is a file of its own.
const level_one = "scenes/main.json";
const level_two = "scenes/level2.json";

/// What the gate changes, in one place so the determinism run and the
/// read-back step name the same values.
const window_title = "Two Levels";
const gravity_y: f32 = -12;
const door_fade: f32 = 0.5;

fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// A throwaway, **git-backed platformer** project, opened with level one
/// loaded. git is on because "every change is a plain file" is a claim about
/// what gets committed, and only a real repository can answer it.
const Gate = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Gate {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "platformer", "Gate", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Gate) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Gate) api.Ops {
        return self.session.ops();
    }

    fn find(self: *Gate, name: []const u8) !Entity {
        return self.session.findEntityByName(name) orelse {
            std.debug.print("no entity called \"{s}\"\n", .{name});
            return error.NoSuchEntity;
        };
    }

    fn spawn(self: *Gate, name: []const u8, components_json: []const u8) !Entity {
        return self.ops().spawn(.{ .name = name, .components_json = components_json });
    }

    fn stepSeconds(self: *Gate, seconds: f32) !void {
        const frames: u32 = @intFromFloat(@round(seconds * @as(f32, @floatFromInt(fps))));
        return self.ops().step(@max(frames, 1));
    }

    /// **One direct edit, one commit**: the same `edit:` checkpoint the
    /// editor makes after a sheet's Apply or a drawer change. It must commit
    /// something — a checkpoint that finds nothing to commit means the change
    /// never reached a file.
    fn checkpoint(self: *Gate, summary: []const u8) !void {
        const result = try self.ops().checkpoint(allocator, .{ .summary = summary, .kind = .direct_edit });
        defer Session.freeCheckpointResult(allocator, result);
        if (result.files_changed == 0) {
            std.debug.print("checkpoint \"{s}\" committed nothing\n", .{summary});
            return error.NothingCommitted;
        }
    }

    /// `git <args>` in the project; the caller frees stdout.
    fn git(self: *Gate, args: []const []const u8) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.appendSlice(allocator, &.{ "git", "--git-dir=.git", "--work-tree=." });
        try argv.appendSlice(allocator, args);
        const result = try std.process.run(allocator, std.testing.io, .{
            .argv = argv.items,
            .cwd = .{ .path = self.root },
        });
        defer allocator.free(result.stderr);
        errdefer allocator.free(result.stdout);
        if (!result.term.success()) {
            std.debug.print("git {s} failed: {s}\n", .{ args[0], result.stderr });
            return error.GitFailed;
        }
        return result.stdout;
    }

    fn expectHead(self: *Gate, subject: []const u8) !void {
        const raw = try self.git(&.{ "log", "-1", "--format=%s" });
        defer allocator.free(raw);
        try expectEqualStrings(subject, std.mem.trim(u8, raw, " \r\n"));
    }

    /// A file as COMMITTED at HEAD — what a teammate, a checkout and the
    /// agent's next session get, as opposed to what this process holds.
    fn committed(self: *Gate, path: []const u8) ![]u8 {
        const spec = try std.fmt.allocPrint(allocator, "HEAD:{s}", .{path});
        defer allocator.free(spec);
        return self.git(&.{ "show", spec });
    }

    /// Nothing is left uncommitted: every change the gate made is in a commit.
    fn expectNothingUncommitted(self: *Gate) !void {
        const status = try self.git(&.{ "status", "--porcelain" });
        defer allocator.free(status);
        if (std.mem.trim(u8, status, " \r\n").len != 0) {
            std.debug.print("uncommitted after the gate:\n{s}\n", .{status});
            return error.Uncommitted;
        }
    }

    /// **`check`, as the agent runs it before it says "done"**: zero errors.
    /// Warnings are printed (a template may carry some) but do not fail.
    fn expectCheckClean(self: *Gate, label: []const u8) !void {
        try expectCheckCleanIn(self.session, label);
    }
};

fn expectCheckCleanIn(session: *Session, label: []const u8) !void {
    const result = try session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var errors: usize = 0;
    for (result.diagnostics) |diagnostic| {
        if (diagnostic.severity != .err) continue;
        errors += 1;
        std.debug.print("check after {s}: {s}: {s}\n", .{ label, diagnostic.path orelse "-", diagnostic.message });
    }
    try expectEqual(@as(usize, 0), errors);
    try expect(result.ok);
}

/// Whether `check` said something of `severity` about `path` whose message
/// holds every one of `needles`.
fn checkSays(session: *Session, severity: api.Severity, path: []const u8, needles: []const []const u8) !bool {
    const result = try session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    for (result.diagnostics) |diagnostic| {
        if (diagnostic.severity != severity) continue;
        const where = diagnostic.path orelse continue;
        if (!std.mem.eql(u8, where, path)) continue;
        const all = for (needles) |needle| {
            if (std.mem.indexOf(u8, diagnostic.message, needle) == null) break false;
        } else true;
        if (all) return true;
    }
    for (result.diagnostics) |diagnostic| {
        std.debug.print("  check: {s} {s}: {s}\n", .{ @tagName(diagnostic.severity), diagnostic.path orelse "-", diagnostic.message });
    }
    return false;
}

/// The named entity's components in a scene FILE (not the live world), as the
/// parsed JSON object — what an agent reading the file sees.
fn entityInFile(arena: std.mem.Allocator, bytes: []const u8, name: []const u8) !std.json.ObjectMap {
    const document = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    const entities = document.object.get("entities") orelse return error.NotAScene;
    for (entities.array.items) |entity| {
        const found = entity.object.get("name") orelse continue;
        if (found != .string or !std.mem.eql(u8, found.string, name)) continue;
        const parts = entity.object.get("components") orelse return error.NoComponents;
        return parts.object;
    }
    return error.NoSuchEntityInFile;
}

fn number(value: std.json.Value) !f64 {
    return switch (value) {
        .integer => |whole| @floatFromInt(whole),
        .float => |real| real,
        else => error.NotANumber,
    };
}

// ─── The changes, one function each ───────────────────────────────────────
//
// Each is a person's action through the op the editor's own control calls,
// followed by the checkpoint the editor makes for it. Steps call them one at a
// time; step 7 and step 9 run them all.

/// Level two: the template's level saved as a second file, then made its own
/// (a marker only level two has), then level one opened again.
fn makeLevelTwo(gate: *Gate) !void {
    try gate.ops().saveScene(level_two);
    _ = try gate.spawn("Level Two", "{\"Transform\":{\"position\":[0,2,-6]}}");
    try gate.ops().saveScene(level_two);
    try gate.ops().loadScene(level_one);
    try gate.checkpoint("Made level two");
}

/// The door: a `SceneLoader` round the player's start, naming level two, with
/// a fade. The player starts inside it, so Play sets it off on the first frame.
fn addDoor(gate: *Gate) !void {
    const json = try std.fmt.allocPrint(allocator,
        \\{{"Transform":{{"position":[0,0.6,2]}},
        \\  "SceneLoader":{{"scene":"{s}","fade":{d},"filter_tag":"player","size":[1,1,1]}}}}
    , .{ level_two, door_fade });
    defer allocator.free(json);
    _ = try gate.spawn("Door", json);
    try gate.checkpoint("Added a door to level two");
}

/// The two `/settings` values — through the ops the sheet's two Apply buttons
/// call, one checkpoint each, as the editor records them.
fn changeSettings(gate: *Gate) !void {
    try gate.ops().setWindowSettings("{\"title\":\"" ++ window_title ++ "\"}");
    try gate.checkpoint("Set the window title");
    try gate.ops().setPhysicsSettings("{\"gravity\":[0,-12,0]}");
    try gate.checkpoint("Set gravity");
}

/// The metal crate, tagged so the tree can colour and select it.
fn addMetalCrate(gate: *Gate) !void {
    _ = try gate.spawn("Crate",
        \\{"Transform":{"position":[2,0.5,0]},
        \\ "MeshRenderer":{"mesh":"cube","material":"metal"},
        \\ "Tag":{"value":"loot"}}
    );
    try gate.checkpoint("Added a metal crate");
}

/// The sky: an `Environment` on its own entity with the lighting on and
/// linear fog through `set_component`, then the `noon` preset through
/// `set_environment` — the op the drawer's Noon button calls.
fn giveLevelOneASky(gate: *Gate) !Entity {
    const sky = try gate.spawn("Environment", "{}");
    try gate.ops().setComponent(.{
        .entity = sky,
        .component = "Environment",
        .fields_json = "{\"sky\":\"gradient\",\"ambient_intensity\":1,\"reflection_intensity\":1,\"fog\":\"linear\",\"fog_end\":60}",
    });
    try gate.ops().setEnvironment("{\"preset\":\"noon\"}");
    try gate.checkpoint("Gave level one a noon sky");
    return sky;
}

/// The tree's colours: the template's coins pinned to yellow, the loot to a
/// custom hex.
fn colourTags(gate: *Gate) !void {
    try gate.ops().setTagColor(.{ .tag = "coin", .color = "yellow" });
    try gate.ops().setTagColor(.{ .tag = "loot", .color = "#c0c0c0" });
    try gate.checkpoint("Coloured the coin and loot tags");
}

// ─── Step 1: two levels, two plain files ───────────────────────────────────

test "gate 12 step 1: level two is its own plain scene file, committed, and check reads both levels" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    try makeLevelTwo(&gate);

    // Level one is open again, and it does not have level two's marker.
    try expectEqualStrings(level_one, gate.session.scene_path.?);
    try expect(gate.session.findEntityByName("Level Two") == null);
    try gate.expectHead("edit: Made level two");

    // Both files, as committed: level two has the player AND its marker.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const two = try gate.committed(level_two);
    defer allocator.free(two);
    _ = try entityInFile(arena, two, "Player");
    _ = try entityInFile(arena, two, "Level Two");
    const one = try gate.committed(level_one);
    defer allocator.free(one);
    _ = try entityInFile(arena, one, "Player");
    try std.testing.expectError(error.NoSuchEntityInFile, entityInFile(arena, one, "Level Two"));

    try gate.expectCheckClean("level two");
}

/// What `prefabs/player.json` is called, and the player's numbers in it.
const player_prefab = "prefabs/player.json";
const player_speed: f64 = 6;
const player_jump: f64 = 1.7;
const level_two_speed: f64 = 9;
const applied_jump: f64 = 2.2;

/// The named entity's whole entry in a scene FILE (id, name, `prefab`,
/// `components`), as the parsed JSON object.
fn entryInFile(arena: std.mem.Allocator, bytes: []const u8, name: []const u8) !std.json.ObjectMap {
    const document = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    const entities = document.object.get("entities") orelse return error.NotAScene;
    for (entities.array.items) |entity| {
        const found = entity.object.get("name") orelse continue;
        if (found != .string or !std.mem.eql(u8, found.string, name)) continue;
        return entity.object;
    }
    return error.NoSuchEntityInFile;
}

/// The prefab an instance entry names — `"prefab": "path"` or
/// `"prefab": {"source": "path", …}` (docs/PROJECT_FORMAT.md → "Prefabs").
fn prefabSource(entry: std.json.ObjectMap) ![]const u8 {
    const value = entry.get("prefab") orelse return error.NotAnInstance;
    return switch (value) {
        .string => |path| path,
        .object => |object| (object.get("source") orelse return error.NotAnInstance).string,
        else => error.NotAnInstance,
    };
}

/// The component NAMES an instance entry stores (its overrides), sorted.
fn storedComponents(arena: std.mem.Allocator, entry: std.json.ObjectMap) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    if (entry.get("components")) |parts| {
        for (parts.object.keys()) |key| try names.append(arena, key);
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return names.items;
}

/// `PlayerController.<field>` of the live `Player`.
fn playerNumber(session: *Session, comptime field: []const u8) !f64 {
    const player = session.findEntityByName("Player") orelse return error.NoPlayer;
    const controller = session.world.getComponent(player, components.PlayerController) orelse return error.NoController;
    return @field(controller, field);
}

/// **Steps 2 and 2b's prefab**: level one's Player made `prefabs/player.json`,
/// level two's copy of it replaced by an instance with ONE override. Leaves
/// level one open.
fn makePlayerPrefab(gate: *Gate) !void {
    const made = try gate.ops().makePrefab(allocator, .{ .entity = try gate.find("Player") });
    defer Session.freeMadePrefab(allocator, made);
    try expectEqualStrings(player_prefab, made.path);
    try gate.checkpoint("Made prefab " ++ player_prefab ++ " from Player");

    // Level two: the copy it was made with goes, an instance comes in where it
    // stood, and it runs faster there.
    try gate.ops().loadScene(level_two);
    try gate.ops().destroy(try gate.find("Player"));
    const instance = try gate.ops().instantiate(.{ .path = player_prefab, .position = .{ 0, 0.6, 2 } });
    try expectEqualStrings("Player", gate.session.world.getName(instance).?);
    try gate.ops().setComponent(.{ .entity = instance, .component = "PlayerController", .fields_json = "{\"speed\":9}" });
    try gate.ops().saveScene(level_two);
    try gate.ops().loadScene(level_one);
    try gate.checkpoint("Level two's player is the prefab, and faster");
}

// ─── Step 2: the player is a prefab (the prefabs stream) ─────────────

test "gate 12 step 2: the player is a prefab instanced in both levels with one override" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    try makeLevelTwo(&gate);
    try makePlayerPrefab(&gate);
    try gate.expectHead("edit: Level two's player is the prefab, and faster");

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. The prefab, as committed: a scene-shaped file whose one root carries
    //    the template's numbers.
    const prefab_bytes = try gate.committed(player_prefab);
    defer allocator.free(prefab_bytes);
    {
        const on_disk = try gate.session.project.readFile(allocator, player_prefab, 1 << 20);
        defer allocator.free(on_disk);
        try expectEqualStrings(on_disk, prefab_bytes);
        const root = try entityInFile(arena, prefab_bytes, "Player");
        const controller = root.get("PlayerController").?.object;
        try expectEqual(player_speed, try number(controller.get("speed").?));
        try std.testing.expectApproxEqAbs(player_jump, try number(controller.get("jump_height").?), 1e-6);
        try std.testing.expectApproxEqAbs(@as(f64, 0.35), try number(root.get("CharacterBody").?.object.get("radius").?), 1e-6);
        try expectEqualStrings("player", root.get("Tag").?.object.get("value").?.string);
    }

    // 2. Level one's Player is an instance that stores its placement and nothing
    //    of the prefab's.
    const one = try gate.committed(level_one);
    defer allocator.free(one);
    {
        const entry = try entryInFile(arena, one, "Player");
        try expectEqualStrings(player_prefab, try prefabSource(entry));
        const stored = try storedComponents(arena, entry);
        try expectEqual(@as(usize, 1), stored.len);
        try expectEqualStrings("Transform", stored[0]);
        const transform = entry.get("components").?.object.get("Transform").?.object;
        try expectEqual(@as(usize, 1), transform.count());
        const position = transform.get("position").?.array.items;
        try std.testing.expectApproxEqAbs(@as(f64, 0), try number(position[0]), 1e-6);
        try std.testing.expectApproxEqAbs(@as(f64, 0.6), try number(position[1]), 1e-6);
        try std.testing.expectApproxEqAbs(@as(f64, 2), try number(position[2]), 1e-6);
    }

    // 3. Level two's instance stores exactly one override beyond its placement:
    //    PlayerController.speed 9.
    const two = try gate.committed(level_two);
    defer allocator.free(two);
    {
        const entry = try entryInFile(arena, two, "Player");
        try expectEqualStrings(player_prefab, try prefabSource(entry));
        const stored = try storedComponents(arena, entry);
        try expectEqual(@as(usize, 2), stored.len);
        try expectEqualStrings("PlayerController", stored[0]);
        try expectEqualStrings("Transform", stored[1]);
        const controller = entry.get("components").?.object.get("PlayerController").?.object;
        try expectEqual(@as(usize, 1), controller.count());
        try expectEqual(level_two_speed, try number(controller.get("speed").?));
    }

    // 4. Loaded, each level's player reads its own speed and the prefab's jump.
    try expectEqual(player_speed, try playerNumber(gate.session, "speed"));
    try std.testing.expectApproxEqAbs(player_jump, try playerNumber(gate.session, "jump_height"), 1e-6);
    try gate.ops().loadScene(level_two);
    try expectEqual(level_two_speed, try playerNumber(gate.session, "speed"));
    try std.testing.expectApproxEqAbs(player_jump, try playerNumber(gate.session, "jump_height"), 1e-6);

    // 5. `check` reads the prefab and both levels without an error, and
    //    nothing is left uncommitted.
    try gate.expectCheckClean("the player prefab");
    try gate.expectNothingUncommitted();
}

test "gate 12 step 2b: a prefab edit reaches both levels, the override survives, a broken reference is a check error" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    try makeLevelTwo(&gate);
    try makePlayerPrefab(&gate);
    const one_before = try gate.committed(level_one);
    defer allocator.free(one_before);
    const two_before = try gate.committed(level_two);
    defer allocator.free(two_before);

    // 1. Apply to prefab, from level one's instance, with jump_height 2.2: the
    //    prefab says 2.2 and neither scene file changes a byte — an instance
    //    stores no copy of what its prefab holds.
    const player = try gate.find("Player");
    try gate.ops().setComponent(.{ .entity = player, .component = "PlayerController", .fields_json = "{\"jump_height\":2.2}" });
    const applied = try gate.ops().applyPrefab(allocator, .{ .entity = player });
    defer Session.freeAppliedPrefab(allocator, applied);
    try expectEqualStrings(player_prefab, applied.path);
    try gate.checkpoint("Applied Player to " ++ player_prefab);
    try gate.expectHead("edit: Applied Player to " ++ player_prefab);
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const prefab_bytes = try gate.committed(player_prefab);
        defer allocator.free(prefab_bytes);
        const root = try entityInFile(arena_state.allocator(), prefab_bytes, "Player");
        try std.testing.expectApproxEqAbs(applied_jump, try number(root.get("PlayerController").?.object.get("jump_height").?), 1e-6);
        const one_after = try gate.committed(level_one);
        defer allocator.free(one_after);
        try expectEqualStrings(one_before, one_after);
        const two_after = try gate.committed(level_two);
        defer allocator.free(two_after);
        try expectEqualStrings(two_before, two_after);
    }

    // 2. Level two: the prefab's new jump, its own speed. Level one: both the
    //    prefab's.
    try gate.ops().loadScene(level_two);
    try std.testing.expectApproxEqAbs(applied_jump, try playerNumber(gate.session, "jump_height"), 1e-6);
    try expectEqual(level_two_speed, try playerNumber(gate.session, "speed"));
    try gate.ops().loadScene(level_one);
    try std.testing.expectApproxEqAbs(applied_jump, try playerNumber(gate.session, "jump_height"), 1e-6);
    try expectEqual(player_speed, try playerNumber(gate.session, "speed"));

    // 3. Revert overrides on level two's instance: speed 6, and its entry keeps
    //    only where it stands.
    try gate.ops().loadScene(level_two);
    try gate.ops().revertOverrides(.{ .entity = try gate.find("Player") });
    try expectEqual(player_speed, try playerNumber(gate.session, "speed"));
    try gate.checkpoint("Reverted Player to its prefab");
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const two = try gate.committed(level_two);
        defer allocator.free(two);
        const entry = try entryInFile(arena_state.allocator(), two, "Player");
        const stored = try storedComponents(arena_state.allocator(), entry);
        try expectEqual(@as(usize, 1), stored.len);
        try expectEqualStrings("Transform", stored[0]);
    }
    try gate.expectCheckClean("the applied and reverted prefab");

    // 4. A hand edit pointing level two's instance at a prefab that is not
    //    there: an error at level two's file, naming the missing prefab.
    {
        const scene = try gate.session.project.readFile(allocator, level_two, 1 << 22);
        defer allocator.free(scene);
        const broken = try std.mem.replaceOwned(u8, allocator, scene, "\"" ++ player_prefab ++ "\"", "\"prefabs/nope.json\"");
        defer allocator.free(broken);
        try expect(!std.mem.eql(u8, scene, broken));
        try gate.session.project.writeFile(level_two, broken);
        try expect(try checkSays(gate.session, .err, level_two, &.{"prefabs/nope.json"}));
        try gate.session.project.writeFile(level_two, scene);
    }
    try gate.expectCheckClean("the prefab reference, put back");
}

// ─── Step 3: the door, behind a fade ──────────────────────────────────────

test "gate 12 step 3: a door SceneLoader fades, then opens level two, and its fields read back from the file" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    try makeLevelTwo(&gate);
    try addDoor(&gate);
    try gate.expectHead("edit: Added a door to level two");

    // The door is a plain row of the committed level-one file.
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const one = try gate.committed(level_one);
        defer allocator.free(one);
        const door = try entityInFile(arena_state.allocator(), one, "Door");
        const loader = door.get("SceneLoader") orelse return error.NoLoaderInFile;
        try expectEqualStrings(level_two, loader.object.get("scene").?.string);
        try std.testing.expectApproxEqAbs(@as(f64, door_fade), try number(loader.object.get("fade").?), 1e-6);
        try expectEqualStrings("player", loader.object.get("filter_tag").?.string);
    }
    try gate.expectCheckClean("the door");

    // Play: the player starts inside the door. Half the fade in, the swap has
    // not happened — the fade is real time, not a cut.
    try gate.ops().setPlayState(.playing);
    try gate.stepSeconds(door_fade / 2);
    const door = try gate.find("Door");
    const loader = gate.session.world.getComponent(door, components.SceneLoader).?;
    try expect(loader.fading);
    try expect(loader.progress > 0.2 and loader.progress < 0.8);
    try expect(gate.session.findEntityByName("Level Two") == null);

    // Past the end of the fade: level two is the world.
    try gate.stepSeconds(door_fade);
    _ = try gate.find("Level Two");
    try expect(gate.session.findEntityByName("Door") == null);
    try expectEqualStrings(level_two, gate.session.scene_path.?);
}

test "gate 12 step 3b: the door loads level two ADDITIVELY behind the fade, and unloading takes only it away" {
    // ADDITIVE SCENES. On the project step 3 leaves, with the door set
    // to additive (`SceneLoader.mode`, the same `set_component` the drawer's
    // Mode dropdown makes):
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    try makeLevelTwo(&gate);
    try addDoor(&gate);
    try gate.ops().setComponent(.{ .entity = try gate.find("Door"), .component = "SceneLoader", .fields_json = "{\"mode\":\"additive\"}" });
    try gate.checkpoint("Made the door load level two under level one");

    //  1. The door's row in `scenes/main.json` carries the additive flag, and
    //     `check` is clean.
    const committed_one = try gate.committed(level_one);
    defer allocator.free(committed_one);
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const door = try entityInFile(arena_state.allocator(), committed_one, "Door");
        const loader = door.get("SceneLoader") orelse return error.NoLoaderInFile;
        try expectEqualStrings("additive", loader.object.get("mode").?.string);
        try expectEqualStrings(level_two, loader.object.get("scene").?.string);
    }
    try gate.expectCheckClean("the additive door");

    //  2. Play: after `door_fade / 2` s the fade is under way (progress 0.2 …
    //     0.8) and level two's "Level Two" marker is not in the world; after
    //     another `door_fade` s the world holds BOTH level one's entities
    //     (Player, Door, Game) AND level two's marker, and play is STILL on.
    const level_one_entities = gate.session.world.entityCount();
    try gate.ops().setPlayState(.playing);
    try gate.stepSeconds(door_fade / 2);
    {
        const loader = gate.session.world.getComponent(try gate.find("Door"), components.SceneLoader).?;
        try expect(loader.fading);
        try expect(loader.progress > 0.2 and loader.progress < 0.8);
        try expect(gate.session.findEntityByName("Level Two") == null);
        // The picture is part way to the fade colour.
        const fade = gate.session.sceneFade().alpha;
        try expect(fade > 0.2 and fade < 0.8);
    }
    try gate.stepSeconds(door_fade);
    for ([_][]const u8{ "Player", "Door", "Game", "Level Two" }) |name| _ = try gate.find(name);
    try expectEqual(api.PlayState.playing, gate.session.play_state);
    // The door is spent (it disarms itself), so standing in it does not load
    // level two twice.
    try expect(!gate.session.world.getComponent(try gate.find("Door"), components.SceneLoader).?.enabled);

    //  3. `list_scenes` — the "what is loaded" answer, also `zigame scenes ls`
    //     and the `/scenes` sheet — lists both files as loaded, level one as
    //     the base.
    {
        const list = try gate.ops().listScenes(allocator);
        defer Session.freeSceneList(allocator, list);
        var saw_one = false;
        var saw_two = false;
        for (list) |row| {
            if (std.mem.eql(u8, row.path, level_one)) {
                try expect(row.loaded and row.base);
                saw_one = true;
            }
            if (std.mem.eql(u8, row.path, level_two)) {
                try expect(row.loaded and !row.base);
                saw_two = true;
            }
        }
        try expect(saw_one and saw_two);
    }

    //  4. `save_scene` does not write level two's entities into
    //     `scenes/main.json`: after Stop (which puts back the one-scene world
    //     Play started from), level one's file is byte-identical to its
    //     committed bytes — and so it is with level two loaded under it in
    //     the editor, saved scene by scene.
    try gate.ops().setPlayState(.stopped);
    try expectEqual(@as(usize, 1), gate.session.scene_set.count);
    try gate.ops().saveScene(level_one);
    {
        const saved = try gate.session.project.readFile(allocator, level_one, 1 << 22);
        defer allocator.free(saved);
        try expectEqualStrings(committed_one, saved);
    }
    try gate.ops().loadSceneWith(.{ .path = level_two, .mode = .additive });
    _ = try gate.find("Level Two");
    try gate.ops().saveScene(level_one);
    {
        const saved = try gate.session.project.readFile(allocator, level_one, 1 << 22);
        defer allocator.free(saved);
        try expectEqualStrings(committed_one, saved);
        try expect(std.mem.indexOf(u8, saved, "Level Two") == null);
    }

    //  5. `load_scene` with `unload` on level two removes the marker and
    //     nothing of level one's.
    try gate.ops().loadSceneWith(.{ .path = level_two, .mode = .unload });
    try expect(gate.session.findEntityByName("Level Two") == null);
    for ([_][]const u8{ "Player", "Door", "Game" }) |name| _ = try gate.find(name);
    try expectEqual(level_one_entities, gate.session.world.entityCount());
    try gate.expectNothingUncommitted();

    //  6. A door naming `scenes/nope.json` is a `check` ERROR at
    //     `scenes/main.json` naming `scenes/nope.json`.
    try gate.ops().setComponent(.{ .entity = try gate.find("Door"), .component = "SceneLoader", .fields_json = "{\"scene\":\"scenes/nope.json\"}" });
    try gate.ops().saveScene(level_one);
    try expect(try checkSays(gate.session, .err, level_one, &.{"scenes/nope.json"}));
}

// ─── Step 4: the window title and gravity ─────────────────────────────────

test "gate 12 step 4: the window title and gravity land in project.json, committed, read back by the doors and a second session" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    try changeSettings(&gate);
    try gate.expectHead("edit: Set gravity");

    // The file as committed, read the way an agent reads it: as JSON.
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const manifest = try gate.committed("project.json");
        defer allocator.free(manifest);
        const document = try std.json.parseFromSliceLeaky(std.json.Value, arena, manifest, .{});
        const window = document.object.get("window") orelse return error.NoWindowInFile;
        try expectEqualStrings(window_title, window.object.get("title").?.string);
        const gravity = document.object.get("gravity") orelse return error.NoGravityInFile;
        try expectEqual(@as(usize, 3), gravity.array.items.len);
        try expectEqual(@as(f64, 0), try number(gravity.array.items[0]));
        try expectEqual(@as(f64, gravity_y), try number(gravity.array.items[1]));
        try expectEqual(@as(f64, 0), try number(gravity.array.items[2]));
    }

    // The doors the agent reads through.
    {
        const window_json = try gate.ops().getWindowSettings(allocator);
        defer allocator.free(window_json);
        const window = try std.json.parseFromSlice(@import("../project/manifest.zig").Window, allocator, window_json, .{});
        defer window.deinit();
        try expectEqualStrings(window_title, window.value.title);
        const physics_json = try gate.ops().getPhysicsSettings(allocator);
        defer allocator.free(physics_json);
        const physics = try std.json.parseFromSlice(@import("../project/physics_settings.zig").Settings, allocator, physics_json, .{});
        defer physics.deinit();
        try expectEqual(gravity_y, physics.value.gravity[1]);
    }
    try gate.expectCheckClean("the settings");

    // A second session — the agent's next `zigame check`, a teammate's editor —
    // reads the same values from the same file.
    const second = try Session.open(allocator, blocking_io.io(), gate.root);
    defer second.deinit();
    try expectEqualStrings(window_title, second.project.manifest().window.?.title);
    try expectEqual(gravity_y, (try second.project.manifest().physicsSettings()).gravity[1]);
    try expectCheckCleanIn(second, "the settings, in a second session");
}

/// How far a dynamic ball falls from rest in `seconds` of Play, in metres.
fn fallInPlay(gate: *Gate, seconds: f32) !f32 {
    const ball = try gate.spawn("Falling ball",
        \\{"Transform":{"position":[8,20,-8]},
        \\ "RigidBody":{"motion":"dynamic","mass":1,"linear_damping":0,"angular_damping":0},
        \\ "Collider":{"shape":"sphere","radius":0.25}}
    );
    try gate.ops().setPlayState(.playing);
    try gate.stepSeconds(seconds);
    const height = gate.session.world.getComponent(ball, components.Transform).?.position[1];
    try gate.ops().setPlayState(.stopped);
    // Stop puts the world back as it was before Play — ball included — so it
    // goes, or the next measurement would fall onto it.
    try gate.ops().destroy(ball);
    return 20 - height;
}

test "gate 12 step 4b: the saved gravity is the gravity a falling body feels" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    // The control first: the template's -9.81 m/s².
    const earth = try fallInPlay(&gate, 0.5);
    try changeSettings(&gate);
    const saved = try fallInPlay(&gate, 0.5);
    // ½·g·t² at t = 0.5 s: 1.23 m under -9.81, 1.5 m under -12 (the step's
    // integration lands a few percent over either). The RATIO is the claim:
    // the body falls 12/9.81 as far, so the setting reached the simulation.
    try expect(earth > 1.1 and earth < 1.45);
    try expect(saved > 1.35 and saved < 1.75);
    try std.testing.expectApproxEqAbs(@as(f32, 12.0 / 9.81), saved / earth, 0.03);
}

// ─── Step 5: a sky with reflections on a metal crate ──────────────────────

test "gate 12 step 5: the metal crate is a plain MeshRenderer row in the committed level" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    try addMetalCrate(&gate);
    try gate.expectHead("edit: Added a metal crate");

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const one = try gate.committed(level_one);
    defer allocator.free(one);
    const crate = try entityInFile(arena_state.allocator(), one, "Crate");
    const renderer = crate.get("MeshRenderer") orelse return error.NoRendererInFile;
    try expectEqualStrings("cube", renderer.object.get("mesh").?.string);
    try expectEqualStrings("metal", renderer.object.get("material").?.string);
    try gate.expectCheckClean("the metal crate");
}

test "gate 12 step 5b: an Environment gives level one a sky and image-based reflections, one per scene, in the file and in check" {
    // ENVIRONMENT, filled in by the environment stream against its real
    // doors. Two readings of the comment written first, and why:
    //  - "set_component … with … the `noon` sun preset": a preset is not a
    //    field (a preset is a WRITE, never a stored mode), so the
    //    Environment's fields go through `set_component` and the preset
    //    through `set_environment`, the op the drawer's Noon button, `zigame
    //    environment . preset noon` and the agent's tool all call. "Image-based
    //    lighting on" is `ambient_intensity` and `reflection_intensity` above
    //    0 — the component has no separate switch; 0 is off.
    //  - "`zigame schema` / the registry": the `schema` op is that door.
    // Everything else is as written.
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    try addMetalCrate(&gate);
    // The platformer has no sky of its own: the Environment is new.
    try expectEqual(@as(usize, 0), components.environment_mod.count(&gate.session.world));

    // 1. One Environment, a gradient sky, the lighting on, the noon sun.
    const sky = try giveLevelOneASky(&gate);
    try gate.expectHead("edit: Gave level one a noon sky");
    const noon = @import("../environment/presets.zig").values(.noon);
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const one = try gate.committed(level_one);
        defer allocator.free(one);
        // Exactly ONE Environment row in the committed file.
        const document = try std.json.parseFromSliceLeaky(std.json.Value, arena, one, .{});
        var rows: usize = 0;
        for (document.object.get("entities").?.array.items) |entity| {
            const parts = entity.object.get("components") orelse continue;
            if (parts.object.get("Environment") != null) rows += 1;
        }
        try expectEqual(@as(usize, 1), rows);
        // …carrying those values by name, the preset's among them: it wrote
        // the sky's colours and intensities, and left the fog it does not own.
        const environment = (try entityInFile(arena, one, "Environment")).get("Environment").?.object;
        try expectEqualStrings("gradient", environment.get("sky").?.string);
        try expectEqualStrings("linear", environment.get("fog").?.string);
        try expectEqual(@as(f64, 60), try number(environment.get("fog_end").?));
        try expectEqual(@as(f64, 1), try number(environment.get("ambient_intensity").?));
        try expectEqual(@as(f64, 1), try number(environment.get("reflection_intensity").?));
        const zenith = environment.get("zenith_color").?.array.items;
        const want: [4]f32 = noon.zenith;
        for (0..3) |lane| try std.testing.expectApproxEqAbs(@as(f64, want[lane]), try number(zenith[lane]), 1e-6);
        // The preset turned the level's own sun: its Light is noon's.
        const sun = (try entityInFile(arena, one, "Sun")).get("Light").?.object;
        try expectEqual(@as(f64, noon.sun_intensity), try number(sun.get("intensity").?));
        // No preset NAME anywhere in the file: it is plain values.
        try expect(std.mem.indexOf(u8, one, "noon") == null);
    }
    try gate.expectCheckClean("the Environment");

    // 2. A second Environment in the same scene is a `check` diagnostic at
    //    `scenes/main.json` naming both entities.
    {
        const second = try gate.spawn("Second Sky", "{\"Environment\":{}}");
        try gate.ops().saveScene(level_one);
        var ids: [2][32]u8 = undefined;
        const first_label = try std.fmt.bufPrint(&ids[0], "\"Environment\" (id {d})", .{sky});
        const second_label = try std.fmt.bufPrint(&ids[1], "\"Second Sky\" (id {d})", .{second});
        try expect(try checkSays(gate.session, .warn, level_one, &.{ "2 Environment components", first_label, second_label }));
        try gate.ops().destroy(second);
        try gate.ops().saveScene(level_one);
        try gate.expectNothingUncommitted();
    }

    // 3. A fresh sandbox opens with a sky.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "sandbox" });
        defer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "Sandbox", .{ .git = false });
        defer project.deinit();
        const bytes = try project.readFile(allocator, "scenes/main.json", 1 << 20);
        defer allocator.free(bytes);
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const environment = (try entityInFile(arena_state.allocator(), bytes, "Environment")).get("Environment") orelse return error.NoSkyInTheSandbox;
        try expectEqualStrings("gradient", environment.object.get("sky").?.string);
    }

    // 4. The schema describes every Environment field — the sky and the
    //    reflections by name — with words the agent can read.
    {
        const schema = try gate.ops().schema(allocator, "Environment");
        defer allocator.free(schema);
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, schema, .{});
        defer parsed.deinit();
        const properties = parsed.value.object.get("properties").?.object;
        for (components.environment_mod.meta.fields) |field| {
            const property = properties.get(field.name) orelse {
                std.debug.print("the Environment schema has no \"{s}\"\n", .{field.name});
                return error.FieldMissingFromSchema;
            };
            try expect(property.object.get("description").?.string.len > 0);
        }
        for ([_][]const u8{ "sky", "zenith_color", "hdri", "ambient_intensity", "reflection_intensity" }) |name| {
            try expect(properties.get(name) != null);
        }
    }
}

// ─── Step 6: the tree's tags have colours, and they are a file ────────────

test "gate 12 step 6: a tag colour is a plain project.json entry, committed, and list_tag_colors reads it back" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    try addMetalCrate(&gate);
    try colourTags(&gate);
    try gate.expectHead("edit: Coloured the coin and loot tags");

    // The committed file: `editor.tag_colors`, keyed by the tag.
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const manifest = try gate.committed("project.json");
        defer allocator.free(manifest);
        const document = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), manifest, .{});
        const editor = document.object.get("editor") orelse return error.NoEditorBlock;
        const colors = editor.object.get("tag_colors") orelse return error.NoTagColors;
        try expectEqualStrings("yellow", colors.object.get("coin").?.string);
        try expectEqualStrings("#c0c0c0", colors.object.get("loot").?.string);
        try expectEqual(@as(usize, 2), colors.object.count());
    }

    // The door the agent reads through: every tag in the open level, with the
    // entities carrying it — the template's ten coins, one player, one crate.
    const list = try gate.ops().listTagColors(allocator);
    defer Session.freeTagColors(allocator, list);
    var coin: ?api.TagColor = null;
    var loot: ?api.TagColor = null;
    var player: ?api.TagColor = null;
    for (list) |row| {
        if (std.mem.eql(u8, row.tag, "coin")) coin = row;
        if (std.mem.eql(u8, row.tag, "loot")) loot = row;
        if (std.mem.eql(u8, row.tag, "player")) player = row;
    }
    try expect(coin.?.saved and std.mem.eql(u8, coin.?.color, "yellow"));
    try expectEqual(@as(u32, 10), coin.?.entities);
    try expect(loot.?.saved and std.mem.eql(u8, loot.?.hex, "#c0c0c0"));
    try expectEqual(@as(u32, 1), loot.?.entities);
    // Nobody coloured the player: it still has a colour, from its name, and
    // says it is not saved.
    try expect(!player.?.saved);
    try expectEqual(@as(usize, 7), player.?.hex.len);
    try gate.expectCheckClean("the tag colours");
}

// ─── Step 7: every change a plain file, read back by a second session ─────

test "gate 12 step 7: every change is its own edit: checkpoint, nothing is left uncommitted, and a second session reads it all back through check" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    try makeLevelTwo(&gate);
    try addDoor(&gate);
    try changeSettings(&gate);
    try addMetalCrate(&gate);
    _ = try giveLevelOneASky(&gate);
    try colourTags(&gate);

    // One commit per change, in order, each with the words the editor uses.
    const log = try gate.git(&.{ "log", "-7", "--format=%s" });
    defer allocator.free(log);
    try expectEqualStrings(
        \\edit: Coloured the coin and loot tags
        \\edit: Gave level one a noon sky
        \\edit: Added a metal crate
        \\edit: Set gravity
        \\edit: Set the window title
        \\edit: Added a door to level two
        \\edit: Made level two
        \\
    , log);
    try gate.expectNothingUncommitted();

    // The agent's next session: a new process opening the same folder.
    const second = try Session.open(allocator, blocking_io.io(), gate.root);
    defer second.deinit();
    try second.loadDefaultScene();
    try expectCheckCleanIn(second, "the whole gate, in a second session");
    try expectEqualStrings(window_title, second.project.manifest().window.?.title);
    try expectEqual(gravity_y, (try second.project.manifest().physicsSettings()).gravity[1]);
    const door = second.findEntityByName("Door") orelse return error.NoDoor;
    const loader = second.world.getComponent(door, components.SceneLoader).?;
    try expectEqualStrings(level_two, loader.getScene());
    try expectEqual(door_fade, loader.fade);
    const crate = second.findEntityByName("Crate") orelse return error.NoCrate;
    try expectEqualStrings("metal", second.world.getComponent(crate, components.MeshRenderer).?.getMaterial());
    // The sky, read back from the file: one Environment, the preset's colours.
    try expectEqual(@as(usize, 1), components.environment_mod.count(&second.world));
    const environment = components.environment_mod.active(&second.world).?;
    try expectEqual(@import("../environment/presets.zig").values(.noon).horizon, environment.horizon_color);
    try expectEqual(components.EnvironmentFog.linear, environment.fog);
    {
        const list = try second.ops().listTagColors(allocator);
        defer Session.freeTagColors(allocator, list);
        var saved: usize = 0;
        for (list) |row| {
            if (row.saved) saved += 1;
        }
        try expectEqual(@as(usize, 2), saved);
    }
    try second.ops().loadScene(level_two);
    _ = second.findEntityByName("Level Two") orelse return error.NoLevelTwo;
}

// ─── Step 8: the mutation checks ──────────────────────────────────────────

test "gate 12 step 8: a broken hand edit to each file is named by check" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    try makeLevelTwo(&gate);
    try colourTags(&gate);

    // A tag colour nobody can draw: a warning naming the tag and the word,
    // and the tree falls back to the tag's own colour rather than failing.
    {
        const manifest = try gate.session.project.readFile(allocator, "project.json", 1 << 20);
        defer allocator.free(manifest);
        const broken = try std.mem.replaceOwned(u8, allocator, manifest, "\"yellow\"", "\"chartreuse\"");
        defer allocator.free(broken);
        try expect(!std.mem.eql(u8, manifest, broken));
        try gate.session.project.writeFile("project.json", broken);
        const second = try Session.open(allocator, blocking_io.io(), gate.root);
        defer second.deinit();
        try expect(try checkSays(second, .warn, "project.json", &.{ "coin", "chartreuse" }));
        const list = try second.ops().listTagColors(allocator);
        defer Session.freeTagColors(allocator, list);
        for (list) |row| {
            if (std.mem.eql(u8, row.tag, "coin")) try expect(!row.saved);
        }
        try gate.session.project.writeFile("project.json", manifest);
    }

    // A collision layer level two never declared: an error at level two's file.
    {
        const scene = try gate.session.project.readFile(allocator, level_two, 1 << 22);
        defer allocator.free(scene);
        const broken = try std.mem.replaceOwned(u8, allocator, scene, "\"name\": \"Level Two\",\n      \"parent\": null,\n      \"components\": {", "\"name\": \"Level Two\",\n      \"parent\": null,\n      \"components\": {\n        \"Collider\": { \"shape\": \"box\", \"layer\": \"lava\" },");
        defer allocator.free(broken);
        try expect(!std.mem.eql(u8, scene, broken));
        try gate.session.project.writeFile(level_two, broken);
        try expect(try checkSays(gate.session, .err, level_two, &.{"lava"}));
        try gate.session.project.writeFile(level_two, scene);
    }

    // A component the engine does not have (the name D20's will have, spelled
    // wrong): an error at level two's file naming it.
    {
        const scene = try gate.session.project.readFile(allocator, level_two, 1 << 22);
        defer allocator.free(scene);
        const broken = try std.mem.replaceOwned(u8, allocator, scene, "\"name\": \"Level Two\",\n      \"parent\": null,\n      \"components\": {", "\"name\": \"Level Two\",\n      \"parent\": null,\n      \"components\": {\n        \"Enviroment\": { \"sky\": \"gradient\" },");
        defer allocator.free(broken);
        try expect(!std.mem.eql(u8, scene, broken));
        try gate.session.project.writeFile(level_two, broken);
        try expect(try checkSays(gate.session, .err, level_two, &.{"Enviroment"}));
        try gate.session.project.writeFile(level_two, scene);
    }

    // A sky naming a panorama that is not there: an error at level one's file
    // naming the path (D20's `check`).
    {
        _ = try giveLevelOneASky(&gate);
        const scene = try gate.session.project.readFile(allocator, level_one, 1 << 22);
        defer allocator.free(scene);
        const broken = try std.mem.replaceOwned(u8, allocator, scene, "\"sky\": \"gradient\"", "\"sky\": \"hdri\"");
        defer allocator.free(broken);
        const pointed = try std.mem.replaceOwned(u8, allocator, broken, "\"hdri\": \"\"", "\"hdri\": \"assets/skies/gone.hdr\"");
        defer allocator.free(pointed);
        try expect(!std.mem.eql(u8, broken, pointed));
        try gate.session.project.writeFile(level_one, pointed);
        try expect(try checkSays(gate.session, .err, level_one, &.{ "assets/skies/gone.hdr", "does not exist" }));
        try gate.session.project.writeFile(level_one, scene);
    }

    // Gravity that is not a number: the manifest refuses, so nothing opens it
    // quietly with the default — the agent's `check` stops at the file, and
    // says where: `manifest.diagnose` names the `gravity` line and quotes it
    // (what `zigame check` and every open error print as
    // `project.json:line:column: error: …`).
    {
        const manifest = try gate.session.project.readFile(allocator, "project.json", 1 << 20);
        defer allocator.free(manifest);
        try gate.ops().setPhysicsSettings("{\"gravity\":[0,-12,0]}");
        const saved = try gate.session.project.readFile(allocator, "project.json", 1 << 20);
        defer allocator.free(saved);
        const start = std.mem.indexOf(u8, saved, "\"gravity\"") orelse return error.NoGravityInFile;
        const end = std.mem.indexOfScalarPos(u8, saved, start, ']') orelse return error.NoGravityInFile;
        const broken = try std.mem.concat(allocator, u8, &.{ saved[0..start], "\"gravity\": [0, \"down\", 0", saved[end..] });
        defer allocator.free(broken);
        try gate.session.project.writeFile("project.json", broken);
        try expect(std.meta.isError(Session.open(allocator, blocking_io.io(), gate.root)));
        const problem = (try manifest_mod.diagnose(allocator, broken)) orelse return error.GravityNotDiagnosed;
        defer allocator.free(problem.message);
        var gravity_line: u64 = 1;
        for (broken[0..start]) |byte| gravity_line += @intFromBool(byte == '\n');
        try expectEqual(gravity_line, problem.line);
        try expect(std.mem.indexOf(u8, problem.message, "\"down\"") != null);
        try gate.session.project.writeFile("project.json", manifest);
    }

    // …and put back, every file checks clean again: the mutations were the
    // only thing wrong.
    try gate.expectCheckClean("the mutations, undone");
}

// ─── Step 9: three runs, byte-identical ───────────────────────────────────

/// The whole of today's gate, once, in a fresh project; answers the three
/// files it leaves, concatenated.
fn runScenario() ![]u8 {
    var gate = try Gate.init();
    defer gate.deinit();
    try makeLevelTwo(&gate);
    try addDoor(&gate);
    try changeSettings(&gate);
    try addMetalCrate(&gate);
    _ = try giveLevelOneASky(&gate);
    try colourTags(&gate);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    for ([_][]const u8{ "project.json", level_one, level_two }) |path| {
        const bytes = try gate.committed(path);
        defer allocator.free(bytes);
        try out.writer.print("--- {s}\n{s}", .{ path, bytes });
    }
    return out.toOwnedSlice();
}

test "gate 12 step 9: three runs of the whole gate commit byte-identical files" {
    if (!hasGit()) return error.SkipZigTest;
    const first = try runScenario();
    defer allocator.free(first);
    for (1..3) |run| {
        const again = try runScenario();
        defer allocator.free(again);
        if (!std.mem.eql(u8, first, again)) {
            std.debug.print("run {d} differs:\n--- first ---\n{s}\n--- now ---\n{s}\n", .{ run, first, again });
            return error.NotDeterministic;
        }
    }
}
