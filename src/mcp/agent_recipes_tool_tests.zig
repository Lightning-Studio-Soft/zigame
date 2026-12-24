//! **Every recipe in the agent guide, run.** Each recipe's example and
//! verification (`project/agent_recipes.zig`) goes through the real MCP tool
//! handlers (`tools.call`) on a fresh `empty` project, in the order the guide
//! prints it, and not one call may come back an error. That is what "the
//! project teaches the agent" has to mean: the calls the guide shows are the
//! calls that work, with the ids a fresh project answers — and the day a tool
//! changes its arguments, a component renames a field or a template changes
//! its ids, this test and not an agent finds out.
//!
//! Also here: `write_agent_files`, the regeneration door `check` names, through
//! the tool.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const recipes = @import("../project/agent_recipes.zig");
const landscape = @import("../terrain/landscape.zig");
const agent_files = @import("../project/agent_files.zig");
const fixture = @import("../ops/gate14/fixture.zig");
const fixtures = @import("../assets/fixtures.zig");
const puppet = @import("../animation/puppet_fixture.zig");
const climb = @import("../animation/climb_fixture.zig");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const Dir = std.Io.Dir;

const Reply = struct {
    text: []const u8,
    failed: bool,
};

fn reply(ctx: tools.Context, tool: []const u8, arguments_json: []const u8) !Reply {
    const arguments = try std.json.parseFromSlice(std.json.Value, ctx.arena, if (arguments_json.len == 0) "{}" else arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    tools.call(ctx, tool, arguments.value.object, &out, &problem) catch |err| {
        std.debug.print("`{s} {s}` did not run: {s} ({s})\n", .{ tool, arguments_json, @errorName(err), problem });
        return err;
    };
    const parsed = try std.json.parseFromSlice(std.json.Value, ctx.arena, document.written(), .{});
    const text = parsed.value.object.get("content").?.array.items[0].object.get("text").?.string;
    return .{ .text = text, .failed = parsed.value.object.get("isError") != null };
}

/// A fresh `empty` project with a Session on it, sandboxed for publishing:
/// no butler, login, signing setup, platform tool or download of this machine
/// is ever seen (AGENTS.md → "Publishing").
const Fresh = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    bin: []u8,
    home: []u8,
    signing: []u8,
    session: *ops_mod.Session,
    arena: std.heap.ArenaAllocator,

    fn init(name: []const u8) !Fresh {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const base = buffer[0..length];
        const root = try std.fs.path.join(allocator, &.{ base, "proj" });
        errdefer allocator.free(root);
        const bin = try std.fs.path.join(allocator, &.{ base, "bin" });
        errdefer allocator.free(bin);
        const home = try std.fs.path.join(allocator, &.{ base, "home" });
        errdefer allocator.free(home);
        const signing = try std.fs.path.join(allocator, &.{ base, "signing.json" });
        errdefer allocator.free(signing);
        try tmp.dir.createDirPath(std.testing.io, "bin");
        try tmp.dir.createDirPath(std.testing.io, "home");

        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", name, .{ .git = fixture.hasGit() });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.signing_config = signing;
        session.publish_host = .{
            .env = fixture.envWith(bin, home),
            .customize_windows_executable = false,
            .tools_env = .{},
            .fetch_runtimes = false,
        };
        return .{ .tmp = tmp, .root = root, .bin = bin, .home = home, .signing = signing, .session = session, .arena = .init(allocator) };
    }

    fn deinit(self: *Fresh) void {
        self.session.deinit();
        self.arena.deinit();
        allocator.free(self.root);
        allocator.free(self.bin);
        allocator.free(self.home);
        allocator.free(self.signing);
        self.tmp.cleanup();
    }

    fn context(self: *Fresh) tools.Context {
        return .{ .arena = self.arena.allocator(), .io = std.testing.io, .ops = self.session.ops(), .project_dir = self.root };
    }
};

/// Run one recipe's example then its verification; answers the reply of the
/// LAST call made to each tool, for the recipe's own assertions.
fn runRecipe(fresh: *Fresh, recipe: *const recipes.Recipe, last: *std.StringHashMap([]const u8)) !void {
    return runRecipeFrom(fresh, recipe, last, null);
}

/// `runRecipe`, with `recipes.download_placeholder` in a step's arguments
/// replaced by `download` (an absolute folder, forward slashes, so it sits in
/// a JSON string as it is).
fn runRecipeFrom(fresh: *Fresh, recipe: *const recipes.Recipe, last: *std.StringHashMap([]const u8), download: ?[]const u8) !void {
    for (recipe.files) |file| try fresh.session.project.writeFile(file.path, file.text);
    const ctx = fresh.context();
    for ([_][]const recipes.Step{ recipe.example, recipe.verify }) |steps| {
        for (steps) |step| {
            if (!step.runs) continue;
            // A checkpoint needs git; a machine without it skips that call.
            if (std.mem.eql(u8, step.tool, "checkpoint") and !fixture.hasGit()) continue;
            const args = if (download) |folder|
                try std.mem.replaceOwned(u8, ctx.arena, step.args, recipes.download_placeholder, folder)
            else
                step.args;
            if (std.mem.indexOf(u8, args, recipes.download_placeholder) != null) {
                std.debug.print("recipe {s}: `{s}` names {s} and this run has no download folder\n", .{ recipe.key, step.tool, recipes.download_placeholder });
                return error.NoDownloadFolder;
            }
            const drives = std.mem.eql(u8, step.tool, "play_look");
            const answer = try reply(ctx, step.tool, if (drives) try withoutPictures(ctx.arena, args) else args);
            // A drive that stops half way still answers, so its words are read.
            const fell_short = drives and (std.mem.indexOf(u8, answer.text, "FAILED") != null or std.mem.indexOf(u8, answer.text, "did NOT happen") != null);
            if (answer.failed or fell_short) {
                std.debug.print("recipe {s}: `{s} {s}` answered an error: {s}\n", .{ recipe.key, step.tool, step.args, answer.text });
                return error.RecipeStepFailed;
            }
            try last.put(step.tool, answer.text);
        }
    }
}

/// A `play_look` step's arguments with every moment's pictures left out: this test has no GPU
/// (`gpu/play_look_render_tests.zig` takes them). All else runs as printed.
fn withoutPictures(arena: std.mem.Allocator, args: []const u8) ![]const u8 {
    var parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, args, .{});
    for (parsed.object.getPtr("moments").?.array.items) |*moment| {
        try moment.object.put(arena, "look", .{ .array = .init(arena) });
    }
    return std.json.Stringify.valueAlloc(arena, parsed, .{});
}

/// The last reply a tool gave in a recipe run. An error, not a `.?`, when the
/// recipe never called it: a mutant must fail one test, not crash them all.
fn lastReply(last: *const std.StringHashMap([]const u8), tool: []const u8) ![]const u8 {
    return last.get(tool) orelse {
        std.debug.print("the recipe never called `{s}`\n", .{tool});
        return error.StepNotRun;
    };
}

test "the behaviours recipe, run as printed: the goal scores 10 and the trace says so" {
    var fresh = try Fresh.init("Behaviours");
    defer fresh.deinit();
    var last = std.StringHashMap([]const u8).init(allocator);
    defer last.deinit();
    try runRecipe(&fresh, recipes.find("behaviours").?, &last);
    // `eval vars.score` after the ball fell through the goal.
    try expect(std.mem.indexOf(u8, try lastReply(&last, "eval"), "10") != null);
    try expect(std.mem.indexOf(u8, try lastReply(&last, "events"), "score") != null);
}

test "the screens recipe, run as printed: nothing is wrong with the help screen in any window and its Close closes it" {
    var fresh = try Fresh.init("Screens");
    defer fresh.deinit();
    var last = std.StringHashMap([]const u8).init(allocator);
    defer last.deinit();
    try runRecipe(&fresh, recipes.find("screens").?, &last);

    var checked = try std.json.parseFromSlice(std.json.Value, allocator, try lastReply(&last, "screen_check"), .{});
    defer checked.deinit();
    try std.testing.expectEqualStrings("1 screen (help) at 800x600, 1920x1080, 3440x1440, 3840x2160 in en, long", checked.value.object.get("checked").?.string);
    const faults = checked.value.object.get("faults").?.array.items;
    for (faults) |fault| std.debug.print("screens recipe: {f}\n", .{std.json.fmt(fault, .{})});
    try std.testing.expectEqual(@as(usize, 0), faults.len);

    // After `ui_accept` on the focused Close, the screen is down.
    var screens = try std.json.parseFromSlice(std.json.Value, allocator, try lastReply(&last, "get_screens"), .{});
    defer screens.deinit();
    // The one the scene lists comes first, then the project's other files.
    const rows = screens.value.array.items;
    try std.testing.expectEqualStrings("help", rows[0].object.get("name").?.string);
    for (rows) |row| try expect(!row.object.get("shown").?.bool);
}

test "the prefabs recipe, run as printed: two crates from one prefab, one gold by override" {
    var fresh = try Fresh.init("Prefabs");
    defer fresh.deinit();
    var last = std.StringHashMap([]const u8).init(allocator);
    defer last.deinit();
    try runRecipe(&fresh, recipes.find("prefabs").?, &last);
    const entity = try lastReply(&last, "get_entity");
    try expect(std.mem.indexOf(u8, entity, "prefabs/crate.json") != null);
    try expect(std.mem.indexOf(u8, entity, "gold") != null);
    try expect(std.mem.indexOf(u8, try lastReply(&last, "list_prefabs"), "prefabs/crate.json") != null);
    try expect(fresh.session.project.exists("prefabs/crate.json"));
}

test "the animation recipe, run as printed: the machine walks, runs, jumps and swings the arms, and check is clean" {
    var fresh = try Fresh.init("Animation");
    defer fresh.deinit();
    const glb = try puppet.puppetGlb(allocator);
    defer allocator.free(glb);
    try fresh.session.project.writeFile("assets/models/hero.glb", glb);
    var last = std.StringHashMap([]const u8).init(allocator);
    defer last.deinit();
    try runRecipe(&fresh, recipes.find("animation") orelse return error.RecipeMissing, &last);
    // What a game lacks for its players is no fault of the recipe's.
    var checked = try std.json.parseFromSlice(std.json.Value, allocator, try lastReply(&last, "check"), .{});
    defer checked.deinit();
    for (checked.value.object.get("diagnostics").?.array.items) |diagnostic| {
        if (std.mem.eql(u8, diagnostic.object.get("severity").?.string, "info")) continue;
        std.debug.print("the animation recipe's check: {f}\n", .{std.json.fmt(diagnostic, .{})});
        return error.CheckNotClean;
    }
    // The hand is there to reach with, every bone of it found.
    try expect(std.mem.indexOf(u8, try lastReply(&last, "limb_stats"), "\"limb\":\"Hand\"") != null);
    try expect(std.mem.indexOf(u8, try lastReply(&last, "limb_stats"), "missing") == null);
    // Held up, the hero walked, then ran; jump and fire took it into the
    // jump with the arms swinging over it.
    const report = try lastReply(&last, "animation_states");
    for ([_][]const u8{
        "\"layer\":\"\",\"state\":\"Jump\"",
        "\"layer\":\"Arms\",\"state\":\"Attack\"",
        "\"from\":\"Idle\",\"to\":\"Walk\"",
        "\"from\":\"Walk\",\"to\":\"Run\"",
        "\"from\":\"Run\",\"to\":\"Jump\"",
    }) |needle| {
        if (std.mem.indexOf(u8, report, needle) == null) {
            std.debug.print("animation_states has no {s}: {s}\n", .{ needle, report });
            return error.MachineNotWhereTheRecipeSays;
        }
    }
    // The swing's event reached the trace.
    try expect(std.mem.indexOf(u8, try lastReply(&last, "events"), "hit") != null);
}

test "the characters recipe, run as printed: shot in the chest the hero falls, lies still and gets up, and check is clean" {
    var fresh = try Fresh.init("Characters");
    defer fresh.deinit();
    const glb = try climb.climberGlb(allocator);
    defer allocator.free(glb);
    try fresh.session.project.writeFile("assets/models/hero.glb", glb);
    var last = std.StringHashMap([]const u8).init(allocator);
    defer last.deinit();
    try runRecipe(&fresh, recipes.find("characters") orelse return error.RecipeMissing, &last);
    const checked = try lastReply(&last, "check");
    for ([_][]const u8{ "clip", "body", "Ragdoll", "ragdoll", "Script" }) |word| {
        if (std.mem.indexOf(u8, checked, word) != null) {
            std.debug.print("the characters recipe's check: {s}\n", .{checked});
            return error.CheckNotClean;
        }
    }
    // Only a shot that met it fells it, and it is told so once.
    const played = try lastReply(&last, "play_look");
    for ([_][]const u8{ "ragdoll_fell", "ragdoll_settled happened", "ragdoll_up happened" }) |needle| {
        if (std.mem.indexOf(u8, played, needle) == null) {
            std.debug.print("the play has no {s}: {s}\n", .{ needle, played });
            return error.NotWhatTheRecipeSays;
        }
    }
    try expect(std.mem.indexOf(u8, try lastReply(&last, "ragdoll_stats"), "animated") != null);
    // The body file it made is the one that fell.
    try expect(fresh.session.project.exists("assets/models/hero.glb.body.json"));
}

test "the landscape recipe, run as printed over a map of ours: check is clean, the height is the file's, and the ball stands on it" {
    var fresh = try Fresh.init("Landscape");
    defer fresh.deinit();
    const side: u32 = 1025;
    const samples = try landscape.samples(allocator, side, .{ .octaves = 4 });
    defer allocator.free(samples);
    if (@import("builtin").cpu.arch.endian() != .little) return error.SkipZigTest;
    try fresh.session.project.writeFile("assets/land.r16", std.mem.sliceAsBytes(samples));
    var last = std.StringHashMap([]const u8).init(allocator);
    defer last.deinit();
    const recipe = recipes.find("landscape") orelse return error.RecipeMissing;
    try runRecipe(&fresh, recipe, &last);
    try expect(std.mem.indexOf(u8, try lastReply(&last, "check"), "height map") == null);
    try expect(std.mem.indexOf(u8, try lastReply(&last, "check"), "Terrain") == null);
    // The ground wears its two materials and grows its trees, as printed.
    const world = &fresh.session.world;
    const lands = world.entitiesWith(components.TerrainScatter);
    try expect(lands.len == 1);
    try expect(world.getComponent(lands[0], components.TerrainMaterials).?.rows().len == 2);
    try expect(world.getComponent(lands[0], components.TerrainScatter).?.used()[0].on_material == 0);
    const over = try std.fmt.parseFloat(f64, try lastReply(&last, "eval"));
    // Half its radius at the least; it may still be on its way down a slope.
    errdefer std.debug.print("the ball is {d} m over the ground\n", .{over});
    try expect(over > 0.3 and over < 10);
}

test "the crowds recipe, run as printed: 500 units walk a second toward the base, the gate sends its wave, an explosion kills some, and the trace says who died" {
    var fresh = try Fresh.init("Crowds");
    defer fresh.deinit();
    // The rows tick on the job system; two threads is enough to prove the
    // path and keeps the test binary's thread count small.
    fresh.session.crowds.threads = 2;
    var last = std.StringHashMap([]const u8).init(allocator);
    defer last.deinit();
    try runRecipe(&fresh, recipes.find("crowds") orelse return error.RecipeMissing, &last);

    // The note's id is the id a fresh project answers.
    const swarm = fresh.session.crowds.instanceOf(3) orelse return error.SwarmIsNotEntity3;
    // They walked toward the base at x = 20: the mean x of the starting
    // units (round the origin, not the gate's wave at x = -20) left it.
    const rows = &swarm.sim.units;
    var sum_x: f64 = 0;
    var alive_rows: u32 = 0;
    for (0..rows.count) |index| {
        if (!rows.isAlive(@intCast(index)) or rows.x[index] < -10) continue;
        sum_x += rows.x[index];
        alive_rows += 1;
    }
    try expect(alive_rows > 0 and sum_x / @as(f64, @floatFromInt(alive_rows)) > 1);

    var stats = try std.json.parseFromSlice(std.json.Value, allocator, try lastReply(&last, "crowd_stats"), .{});
    defer stats.deinit();
    const crowds = stats.value.object.get("crowds").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), crowds.len);
    const alive = crowds[0].object.get("alive").?.integer;
    // 500 at start and the gate's 200, minus what the explosion at the origin killed.
    try std.testing.expectEqual(@as(i64, 700), crowds[0].object.get("spawned").?.integer);
    try expect(alive < 700 and alive > 500);
    try expect(crowds[0].object.get("ticks").?.integer >= 30);
    try expect(crowds[0].object.get("phase_ms").?.object.get("total") != null);

    var damaged = try std.json.parseFromSlice(std.json.Value, allocator, try lastReply(&last, "crowd_damage"), .{});
    defer damaged.deinit();
    try expect(damaged.value.object.get("killed").?.integer > 0);
    try expect(std.mem.indexOf(u8, try lastReply(&last, "events"), "crowd_death") != null);
}

test "the native recipe, run as printed: build_native loads Drift from src/root.zig and a second's steps move the mote 2 m" {
    var fresh = try Fresh.init("Native");
    defer fresh.deinit();
    var last = std.StringHashMap([]const u8).init(allocator);
    defer last.deinit();
    try runRecipe(&fresh, recipes.find("native") orelse return error.RecipeMissing, &last);
    const built = try lastReply(&last, "build_native");
    try expect(std.mem.indexOf(u8, built, "Drift") != null);
    try expect(std.mem.indexOf(u8, built, "drift") != null);
    try expect(std.mem.indexOf(u8, try lastReply(&last, "get_entity"), "Drift") != null);
    // The note's id is the id a fresh project answers; 60 steps of 1/60 s at 2 m/s.
    const transform = fresh.session.world.getComponent(2, components.Transform) orelse return error.MoteIsNotEntity2;
    try expect(@abs(transform.position[2] - 2.0) < 1e-3);
    try expect(std.mem.indexOf(u8, try lastReply(&last, "check"), "\"ok\":true") != null);
}

/// A short mono 16-bit PCM WAV (a quiet tone): a sound every decoder takes.
fn toneWav(samples: u32) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;
    const rate: u32 = 22050;
    try writer.writeAll("RIFF");
    try writer.writeInt(u32, 36 + samples * 2, .little);
    try writer.writeAll("WAVEfmt ");
    try writer.writeInt(u32, 16, .little);
    try writer.writeInt(u16, 1, .little); // PCM
    try writer.writeInt(u16, 1, .little); // mono
    try writer.writeInt(u32, rate, .little);
    try writer.writeInt(u32, rate * 2, .little);
    try writer.writeInt(u16, 2, .little);
    try writer.writeInt(u16, 16, .little);
    try writer.writeAll("data");
    try writer.writeInt(u32, samples * 2, .little);
    for (0..samples) |index| {
        const phase: f32 = @as(f32, @floatFromInt(index)) * 0.12;
        try writer.writeInt(i16, @intFromFloat(@sin(phase) * 3000), .little);
    }
    return out.toOwnedSlice();
}

/// The files the real-game recipe's import steps name, written into `folder`
/// as stand-ins for a downloaded kit: a sky panorama, a 1 m model (the hero),
/// a flat one (the island), a hit sound and the music (an Ogg page header:
/// what the importer checks).
fn writeKit(tmp: *std.testing.TmpDir, folder: []const u8) !void {
    try tmp.dir.createDirPath(std.testing.io, folder);
    var dir = try tmp.dir.openDir(std.testing.io, folder, .{});
    defer dir.close(std.testing.io);
    const sky = try fixtures.skyHdr(allocator, 256);
    defer allocator.free(sky);
    try dir.writeFile(std.testing.io, .{ .sub_path = "sunset_puresky_2k.hdr", .data = sky });
    const model = try fixtures.cubeGlb(allocator);
    defer allocator.free(model);
    try dir.writeFile(std.testing.io, .{ .sub_path = "fox.glb", .data = model });
    // The Look pass's one piece of the world: a flat island, not the fox's
    // cube (an import keeps one file per content, and this one is its own).
    const island = try fixtures.boxGlb(allocator, .{ 4, 0.5, 4 });
    defer allocator.free(island);
    try dir.writeFile(std.testing.io, .{ .sub_path = "island.glb", .data = island });
    const hurt = try toneWav(2205);
    defer allocator.free(hurt);
    try dir.writeFile(std.testing.io, .{ .sub_path = "hurt.wav", .data = hurt });
    try dir.writeFile(std.testing.io, .{ .sub_path = "theme.ogg", .data = &ogg_stand_in });
}

/// The first page header bytes of an Ogg file: what the importer checks of an
/// `.ogg` (array repetition `**` is gone on this Zig master: `@splat`).
const ogg_stand_in: [32]u8 = blk: {
    var bytes: [32]u8 = @splat(0);
    bytes[0..6].* = "OggS\x00\x02".*;
    break :blk bytes;
};

test "the real-game recipe, run as printed from a downloaded kit: a sunset HDRI sky with fog, a restrained grade, the player wearing the kit's model, a hit that flashes and sounds, music, and check clean" {
    var fresh = try Fresh.init("RealGame");
    defer fresh.deinit();
    const recipe = recipes.find("real_game") orelse return error.RecipeMissing;
    try writeKit(&fresh.tmp, "download");
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const length = try fresh.tmp.dir.realPath(std.testing.io, &buffer);
    const download = try std.fs.path.join(allocator, &.{ buffer[0..length], "download" });
    defer allocator.free(download);
    // Forward slashes: the folder sits inside a JSON string as it is.
    std.mem.replaceScalar(u8, download, '\\', '/');

    var last = std.StringHashMap([]const u8).init(allocator);
    defer last.deinit();
    try runRecipeFrom(&fresh, recipe, &last, download);

    const world = &fresh.session.world;
    // Light: the panorama is the sky, the sunset preset turned the sun, fog gives depth.
    const environment_entity = components.environment_mod.owner(world) orelse return error.NoEnvironment;
    const environment = world.getComponent(environment_entity, components.Environment).?;
    try std.testing.expectEqual(components.environment_mod.Sky.hdri, environment.sky);
    try std.testing.expectEqualStrings("assets/skies/sunset_puresky_2k.hdr", environment.getHdri());
    try std.testing.expectEqual(components.environment_mod.Fog.linear, environment.fog);
    try expect(fresh.session.project.exists("assets/skies/sunset_puresky_2k.hdr"));
    const sun = world.getComponent(1, components.LightComponent).?;
    try expect(sun.color[0] > sun.color[2] * 2); // warm, low light
    // The camera's grade is there and gentle.
    const grade = world.getComponent(0, components.PostProcess) orelse return error.NoPostProcess;
    try expect(grade.bloom > 0 and grade.bloom <= 0.3);
    // The player wears the kit's model, flashes and sounds when hit, and the camera follows it.
    const player = recipeEntity(world, "Player") orelse return error.NoPlayer;
    try std.testing.expectEqualStrings("assets/models/fox.glb", world.getComponent(player, components.MeshRenderer).?.getMesh());
    try expect(world.getComponent(player, components.HitFlash) != null);
    try std.testing.expectEqual(@as(u8, 2), world.getComponent(player, components.Health).?.reaction_count);
    try std.testing.expectEqual(player, world.getComponent(0, components.FollowCamera).?.target);
    // The Look pass's one piece of the world wears the kit's other model.
    const island = recipeEntity(world, "Island") orelse return error.NoIsland;
    try std.testing.expectEqualStrings("assets/models/island.glb", world.getComponent(island, components.MeshRenderer).?.getMesh());
    try expect(fresh.session.project.exists("assets/models/island.glb"));
    // Music, from the kit.
    const music_entity = recipeEntity(world, "Music") orelse return error.NoMusic;
    try std.testing.expectEqualStrings("assets/sounds/theme.ogg", world.getComponent(music_entity, components.Music).?.getTrack());
    try expect(fresh.session.project.exists("assets/sounds/hurt.wav"));
    try expect(fresh.session.project.exists("assets/sounds/theme.ogg"));

    // `check` finds nothing missing: every file a row, a mesh or the sky names was imported.
    var checked = try std.json.parseFromSlice(std.json.Value, allocator, try lastReply(&last, "check"), .{});
    defer checked.deinit();
    for (checked.value.object.get("diagnostics").?.array.items) |diagnostic| {
        if (!std.mem.eql(u8, diagnostic.object.get("severity").?.string, "error")) continue;
        std.debug.print("the real-game recipe's scene has an error: {f}\n", .{std.json.fmt(diagnostic, .{})});
        return error.CheckFoundErrors;
    }
}

test "the first-look recipe, run as printed: the fox walks into a mushroom and takes it, the count goes to 1, the sound and the music are made, the camera follows the fox and check is clean" {
    // — a playable first
    // version in minutes from the engine's own pieces, no download.
    var fresh = try Fresh.init("FirstLook");
    defer fresh.deinit();
    const recipe = recipes.find("first_look") orelse return error.FirstLookRecipeMissing;
    var last = std.StringHashMap([]const u8).init(allocator);
    defer last.deinit();
    try runRecipe(&fresh, recipe, &last);

    // The pickup was taken while it played: its variable changed.
    const changed = try lastReply(&last, "play_look");
    if (std.mem.indexOf(u8, changed, "mushrooms = 1") == null) {
        std.debug.print("the fox took no mushroom; play_look answered: {s}\n", .{changed});
        return error.NothingCollected;
    }
    try expect(fresh.session.project.exists("assets/sounds/pickup.wav"));
    try expect(fresh.session.project.exists("assets/music/playful.wav"));

    // After Stop the authored scene is back: the camera follows the fox, the mushroom waits.
    const world = &fresh.session.world;
    const fox = recipeEntity(world, "Fox") orelse return error.NoFox;
    try std.testing.expectEqual(fox, world.getComponent(0, components.FollowCamera).?.target);
    try expect(recipeEntity(world, "Mushroom") != null);
    const music_entity = recipeEntity(world, "Music") orelse return error.NoMusic;
    try std.testing.expectEqualStrings("assets/music/playful.wav", world.getComponent(music_entity, components.Music).?.getTrack());

    var checked = try std.json.parseFromSlice(std.json.Value, allocator, try lastReply(&last, "check"), .{});
    defer checked.deinit();
    for (checked.value.object.get("diagnostics").?.array.items) |diagnostic| {
        if (!std.mem.eql(u8, diagnostic.object.get("severity").?.string, "error")) continue;
        std.debug.print("the first look has an error: {f}\n", .{std.json.fmt(diagnostic, .{})});
        return error.CheckFoundErrors;
    }
}

test "the story recipe, run as printed: the guard is talked to, the gate opens in a film, the quest has its first step and check has nothing to say" {
    var fresh = try Fresh.init("Story");
    defer fresh.deinit();
    var last = std.StringHashMap([]const u8).init(allocator);
    defer last.deinit();
    try runRecipe(&fresh, recipes.find("story") orelse return error.RecipeMissing, &last);
    // One drive: talked to, asked, answered, filmed, and back.
    const drive = try lastReply(&last, "play_look");
    for ([_][]const u8{ "talk_start", "talk_choice", "quest_start", "timeline_start", "gate_open", "quest_step", "timeline_end", "[0, 4.6, 0]", "\"off\"" }) |needle| {
        if (std.mem.indexOf(u8, drive, needle) == null) {
            std.debug.print("the story recipe's drive has no {s}: {s}\n", .{ needle, drive });
            return error.StoryNotTold;
        }
    }
    const files = try lastReply(&last, "get_timeline");
    for ([_][]const u8{ "timelines/gate.timeline.json", "talks/gate.talk.json", "quests/harbour.quest.json", "Guard" }) |needle| {
        if (std.mem.indexOf(u8, files, needle) == null) {
            std.debug.print("get_timeline does not name {s}: {s}\n", .{ needle, files });
            return error.StoryFileMissing;
        }
    }
    var checked = try std.json.parseFromSlice(std.json.Value, allocator, try lastReply(&last, "check"), .{});
    defer checked.deinit();
    for (checked.value.object.get("diagnostics").?.array.items) |diagnostic| {
        std.debug.print("the story recipe's check: {f}\n", .{std.json.fmt(diagnostic, .{})});
        return error.CheckNotClean;
    }
}

/// The lowest-id entity called `name`.
fn recipeEntity(world: *const world_mod.World, name: []const u8) ?world_mod.Entity {
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        const entity_name = world.getName(entity) orelse continue;
        if (std.mem.eql(u8, entity_name, name)) return entity;
    }
    return null;
}

test "the publish recipe, run as printed up to the publish itself, which is the person's to approve" {
    var fresh = try Fresh.init("Publish");
    defer fresh.deinit();
    var last = std.StringHashMap([]const u8).init(allocator);
    defer last.deinit();
    try runRecipe(&fresh, recipes.find("publish").?, &last);
    const saved = try lastReply(&last, "get_publish_settings");
    try expect(std.mem.indexOf(u8, saved, "someone/my-game") != null);
    try expect(std.mem.indexOf(u8, saved, "web") != null);
    _ = try lastReply(&last, "plan_publish");
}

test "write_agent_files through the tool: a stale guide is regenerated, the person's notes kept, and the answer says what it was" {
    var fresh = try Fresh.init("Door");
    defer fresh.deinit();
    const ctx = fresh.context();

    const current = try reply(ctx, "write_agent_files", "");
    try expect(!current.failed);
    try expect(std.mem.indexOf(u8, current.text, "\"before\":\"fresh\"") != null);
    try expect(std.mem.indexOf(u8, current.text, "\"engine\":\"" ++ agent_files.engine_version ++ "\"") != null);

    const project = &fresh.session.project;
    const notes = "\n## Ours\n\nNever rename the Player.\n";
    const old = "<!-- zigame:guide engine=0.0.1 digest=0000000000000000 | old -->\n# Door\n<!-- /zigame:guide -->\n" ++ notes;
    try project.writeFile("AGENTS.md", old);
    const regenerated = try reply(ctx, "write_agent_files", "");
    try expect(!regenerated.failed);
    try expect(std.mem.indexOf(u8, regenerated.text, "\"before\":\"stale\"") != null);
    try expect(std.mem.indexOf(u8, regenerated.text, "\"kept_bytes\":") != null);
    const after = try project.readFile(allocator, "AGENTS.md", 1 << 20);
    defer allocator.free(after);
    try expect(std.mem.endsWith(u8, after, notes));
    try expect(std.mem.startsWith(u8, after, agent_files.begin_prefix ++ "engine=" ++ agent_files.engine_version));

    // `check`, through its own tool, is quiet about the guide again.
    const checked = try reply(ctx, "check", "");
    try expect(std.mem.indexOf(u8, checked.text, "agent guide") == null);

    // A read-only project (a packaged game's own folder) is never written.
    project.side_files = false;
    defer project.side_files = true;
    const refused = try reply(ctx, "write_agent_files", "");
    try expect(refused.failed);
    try expect(std.mem.indexOf(u8, refused.text, "NotSupported") != null);
}

test "check points at the stale guide through its tool, with the door that fixes it" {
    var fresh = try Fresh.init("Stale");
    defer fresh.deinit();
    const ctx = fresh.context();
    try fresh.session.project.writeFile(".claude/CLAUDE.md", "# Stale — a zigame project\n\n" ++ agent_files.legacy_marker ++ "\n\nold\n");
    const checked = try reply(ctx, "check", "");
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, checked.text, .{});
    defer parsed.deinit();
    var found: usize = 0;
    for (parsed.value.object.get("diagnostics").?.array.items) |diagnostic| {
        const path = diagnostic.object.get("path").?;
        if (path != .string or !std.mem.eql(u8, path.string, ".claude/CLAUDE.md")) continue;
        found += 1;
        try std.testing.expectEqualStrings("warn", diagnostic.object.get("severity").?.string);
        try std.testing.expectEqual(@as(i64, 3), diagnostic.object.get("line").?.integer);
        try expect(std.mem.indexOf(u8, diagnostic.object.get("message").?.string, "write_agent_files") != null);
    }
    try std.testing.expectEqual(@as(usize, 1), found);
}

test "the fighting recipe, its files and calls exactly as the project gives them: check is clean, the moves play as their file says, the play test passes and a fight plays to a K.O." {
    var fresh = try Fresh.init("Fighting");
    defer fresh.deinit();
    const recipe = recipes.find("fighting") orelse return error.FightingRecipeMissing;

    // What the test writes is what the project's own files show, byte for byte.
    const shown = try fresh.session.project.readFile(allocator, recipes.pathFor("fighting").?, 64 * 1024);
    defer allocator.free(shown);
    try expect(recipe.files.len >= 3);
    for (recipe.files) |file| {
        if (file.copy_of.len != 0) {
            const copied = try fresh.session.project.readFile(allocator, file.copy_of, 64 * 1024);
            defer allocator.free(copied);
            try std.testing.expectEqualStrings(file.text, copied);
            try expect(std.mem.indexOf(u8, shown, file.copy_of) != null);
        } else {
            const block = try std.fmt.allocPrint(allocator, "\n{s}\n```\n", .{file.text});
            defer allocator.free(block);
            try expect(std.mem.indexOf(u8, shown, block) != null);
        }
        try expect(std.mem.indexOf(u8, shown, file.path) != null);
    }

    var last = std.StringHashMap([]const u8).init(allocator);
    defer last.deinit();
    try runRecipe(&fresh, recipe, &last);

    // Each move, measured by playing it, is what its file says.
    const frames = try lastReply(&last, "fighter_frames");
    if (std.mem.indexOf(u8, frames, "\"agrees\":true") == null or std.mem.indexOf(u8, frames, "\"agrees\":false") != null) {
        std.debug.print("fighter_frames answered {s}\n", .{frames});
        return error.MovesDisagree;
    }
    // The play test it shows passes: the rival knocks out a fighter who stands still.
    const tested = try lastReply(&last, "run_tests");
    if (std.mem.indexOf(u8, tested, "\"failed\":0") == null or std.mem.indexOf(u8, tested, "\"passed\":0") != null) {
        std.debug.print("run_tests answered {s}\n", .{tested});
        return error.PlayTestFailed;
    }
    // So does the fight it plays by hand: hits, then a K.O.
    const events = try lastReply(&last, "events");
    for ([_][]const u8{ "hit", "ko" }) |kind| {
        var buffer: [32]u8 = undefined;
        if (std.mem.indexOf(u8, events, try std.fmt.bufPrint(&buffer, "\"kind\":\"{s}\"", .{kind})) != null) continue;
        std.debug.print("the fight has no {s}; events answered {s}\n", .{ kind, events });
        return error.NoKnockout;
    }
    var checked = try std.json.parseFromSlice(std.json.Value, allocator, try lastReply(&last, "check"), .{});
    defer checked.deinit();
    for (checked.value.object.get("diagnostics").?.array.items) |diagnostic| {
        // The template's own spare screens (ui/pause.json): not this recipe's.
        if (std.mem.indexOf(u8, diagnostic.object.get("message").?.string, "Screens list") != null) continue;
        std.debug.print("the fighting recipe's project has a finding: {f}\n", .{std.json.fmt(diagnostic, .{})});
        return error.CheckFoundSomething;
    }
}

test "facing.lua on a fighter's model, as the project gives it: the one who faces left plays the mirrored copy of its clip" {
    var fresh = try Fresh.init("Facing");
    defer fresh.deinit();
    const recipe = recipes.find("fighting") orelse return error.FightingRecipeMissing;
    var last = std.StringHashMap([]const u8).init(allocator);
    defer last.deinit();
    try runRecipe(&fresh, recipe, &last);

    // The two bodies of the recipe's scene, each with an Animator and the script:
    // the rival's own entity already has its CPU's.
    const ctx = fresh.context();
    for ([_][]const u8{
        "{\"entity\":4,\"component\":\"Animator\",\"fields\":{}}",
        "{\"entity\":6,\"component\":\"Animator\",\"fields\":{}}",
        "{\"entity\":4,\"component\":\"Script\",\"fields\":{\"path\":\"scripts/facing.lua\"}}",
        "{\"entity\":6,\"component\":\"Script\",\"fields\":{\"path\":\"scripts/facing.lua\"}}",
    }) |args| {
        const answer = try reply(ctx, "set_component", args);
        if (answer.failed) {
            std.debug.print("set_component {s} answered {s}\n", .{ args, answer.text });
            return error.SetFailed;
        }
    }
    const script = try fresh.session.project.readFile(allocator, ".zigame/fighting/facing.lua", 8 * 1024);
    defer allocator.free(script);
    try fresh.session.project.writeFile("scripts/facing.lua", script);

    _ = try reply(ctx, "play", "{}");
    _ = try reply(ctx, "step", "{\"frames\":30}");
    const world = &fresh.session.world;
    const right = world.getComponent(4, components.Animator) orelse return error.NoAnimator;
    const left = world.getComponent(6, components.Animator) orelse return error.NoAnimator;
    try std.testing.expectEqualStrings("idle", right.clip[0..right.clip_len]);
    try std.testing.expectEqualStrings("idle_m", left.clip[0..left.clip_len]);
}
