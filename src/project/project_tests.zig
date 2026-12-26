//! Tests for the project format: templates round-trip, create/open, resolve,
//! agent files, schema export and validation.
const std = @import("std");
test {
    _ = @import("rendering_settings_tests.zig");
    _ = @import("metadata_settings_tests.zig");
    _ = @import("editor_settings_tests.zig");
    _ = @import("tag_colors_tests.zig");
    _ = @import("json_patch_tests.zig");
    _ = @import("prompts.zig");
}
const project_mod = @import("project.zig");
const manifest_mod = @import("manifest.zig");
const templates = @import("templates.zig");
const log = @import("../util/log.zig");
const validate = @import("validate.zig");
const action_map = @import("../runtime/action_map.zig");
const agent_files = @import("agent_files.zig");
const serialization = @import("../scene/serialization.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const fixtures = @import("../assets/fixtures.zig");
const fields_registry = @import("../scripting/fields_registry.zig");
const builtin_packages = @import("../packages/builtin.zig");

const Project = project_mod.Project;
const World = world_mod.World;

/// Every template AND every example: the examples are templates with more in
/// them, and every rule a template is held to holds for them too.
const every_template = templates.all ++ templates.examples;

test "an invalid manifest edit leaves the file and loaded manifest unchanged" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(std.testing.allocator, sandbox.path(), "empty", "Keep this project", .{ .git = false });
    defer project.deinit();
    const before = try project.readFile(std.testing.allocator, "project.json", manifest_mod.max_bytes);
    defer std.testing.allocator.free(before);
    try std.testing.expectError(error.InvalidManifest, project.setManifestKey(std.testing.allocator, "name", "4"));
    const after = try project.readFile(std.testing.allocator, "project.json", manifest_mod.max_bytes);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
    try std.testing.expectEqualStrings("Keep this project", project.manifest().name);
}

test "window settings are part of the manifest with defaults and validation" {
    const allocator = std.testing.allocator;
    var parsed = try manifest_mod.parse(allocator,
        \\{"name":"Game","window":{"title":"Moon game","width":800,"height":600,"fullscreen":true,"vsync":false}}
    );
    defer parsed.deinit();
    const window = parsed.value.window.?;
    try std.testing.expectEqualStrings("Moon game", window.title);
    try std.testing.expectEqual(@as(u32, 800), window.width);
    try std.testing.expectEqual(@as(u32, 600), window.height);
    try std.testing.expect(window.fullscreen and !window.vsync);
    const encoded = try manifest_mod.encode(allocator, parsed.value);
    defer allocator.free(encoded);
    var reopened = try manifest_mod.parse(allocator, encoded);
    defer reopened.deinit();
    try std.testing.expectEqual(window.width, reopened.value.window.?.width);
    try std.testing.expect(!reopened.value.window.?.vsync);
    for ([_][]const u8{
        "{\"name\":\"Game\",\"window\":{\"width\":0}}",
        "{\"name\":\"Game\",\"window\":{\"height\":65536}}",
        "{\"name\":\"Game\",\"window\":{\"title\":\"bad\\u0000title\"}}",
    }) |invalid| try std.testing.expectError(error.InvalidWindowSettings, manifest_mod.parse(allocator, invalid));
}

fn builtinRegistry() !registry_mod.ComponentRegistry {
    var registry = registry_mod.ComponentRegistry.init(std.testing.allocator);
    errdefer registry.deinit();
    try components.registerBuiltins(&registry);
    return registry;
}

/// A fresh temp directory plus its absolute path.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        sandbox.len = try sandbox.tmp.dir.realPath(std.testing.io, &sandbox.buffer);
        return sandbox;
    }

    fn path(self: *const Sandbox) []const u8 {
        return self.buffer[0..self.len];
    }

    fn sub(self: *const Sandbox, allocator: std.mem.Allocator, rel: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.path(), rel });
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }
};

test "every template has a manifest and a default scene that round-trips byte-for-byte" {
    for (every_template) |template| {
        // Created on disk, so the registry reads the fields its packages'
        // scripts declare: a coin's `spin_speed` is a field, not a typo.
        var created = try TemplateProject.init(std.testing.allocator, template.name);
        defer created.deinit();
        const registry = created.registry();
        var manifest_seen = false;
        var scene_seen = false;
        for (template.files) |file| {
            if (std.mem.eql(u8, file.path, manifest_mod.file_name)) {
                manifest_seen = true;
                var parsed = try manifest_mod.parse(std.testing.allocator, file.contents);
                defer parsed.deinit();
                try std.testing.expectEqualStrings(template.name, parsed.value.name);
                try std.testing.expectEqualStrings("scenes/main.json", parsed.value.default_scene);
            }
            if (std.mem.eql(u8, file.path, "scenes/main.json")) {
                scene_seen = true;
                try std.testing.expectEqualStrings(file.contents, templates.sceneOf(&template).?);
                var world = World.init(std.testing.allocator);
                defer world.deinit();
                var diag = serialization.Diag{};
                serialization.worldFromJsonDiag(std.testing.allocator, &world, registry, file.contents, &diag) catch |err| {
                    std.debug.print("template {s}: {s}\n", .{ template.name, diag.message() });
                    return err;
                };
                try std.testing.expect(world.entityCount() >= 2);
                const saved = try serialization.worldToJson(std.testing.allocator, &world, registry);
                defer std.testing.allocator.free(saved);
                try std.testing.expectEqualStrings(file.contents, saved);
            }
        }
        try std.testing.expect(manifest_seen);
        try std.testing.expect(scene_seen);
    }
    try std.testing.expect(templates.find("sandbox3d") != null);
    try std.testing.expect(templates.find("platformer") != null);
    try std.testing.expect(templates.find("top_down_2d") != null);
    try std.testing.expect(templates.find("nope") == null);
}

/// Does `template` ship a file at `path`?
fn templateHas(template: *const templates.Template, path: []const u8) bool {
    for (template.files) |file| {
        if (std.mem.eql(u8, file.path, path)) return true;
    }
    return false;
}

/// Load a template's `scenes/main.json` into `world`, through a project
/// created from it (so its packages' script fields are known; `registry` is
/// the caller's for everything after the load).
fn loadTemplateScene(world: *World, registry: *const registry_mod.ComponentRegistry, name: []const u8) !void {
    _ = registry;
    const template = templates.find(name).?;
    var created = try TemplateProject.init(std.testing.allocator, name);
    defer created.deinit();
    try serialization.worldFromJson(std.testing.allocator, world, created.registry(), templates.sceneOf(template).?);
}

/// A template created in a temporary folder, with the registry its scene
/// loads with (`template_test_support.zig`).
const TemplateProject = @import("template_test_support.zig").TemplateRegistry;

/// Does the carried package `name` hold `path` (relative to its folder)?
fn packageHas(name: []const u8, path: []const u8) bool {
    const package = builtin_packages.find(name) orelse return false;
    for (package.files) |file| {
        if (std.mem.eql(u8, file.path, path)) return true;
    }
    return false;
}

/// Does `template` ship `path` — as one of its files, or in a package it names?
fn templateOrPackageHas(template: *const templates.Template, path: []const u8) bool {
    if (templateHas(template, path)) return true;
    const prefix = "packages/";
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    const rest = path[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return false;
    const package_name = rest[0..slash];
    for (template.packages) |named| {
        if (std.mem.eql(u8, named, package_name)) return packageHas(package_name, rest[slash + 1 ..]);
    }
    return false;
}

/// How many entities carry a `Tag` with this value.
fn countTagged(world: *const World, value: []const u8) usize {
    var found: usize = 0;
    for (world.entitiesWith(components.Tag)) |entity| {
        const tag = world.getComponent(entity, components.Tag).?;
        if (std.mem.eql(u8, tag.slice(), value)) found += 1;
    }
    return found;
}

/// The template's file at `path` (the test wants to read a script's source).
fn templateFile(template: *const templates.Template, path: []const u8) []const u8 {
    for (template.files) |file| {
        if (std.mem.eql(u8, file.path, path)) return file.contents;
    }
    return "";
}

test "a template's scene only points at scripts and clips the template ships" {
    for (every_template) |template| {
        var world = World.init(std.testing.allocator);
        defer world.deinit();
        var created = try TemplateProject.init(std.testing.allocator, template.name);
        defer created.deinit();
        try serialization.worldFromJson(std.testing.allocator, &world, created.registry(), templates.sceneOf(&template).?);
        for (world.entitiesWith(components.ScriptComponent)) |entity| {
            const script = world.getComponent(entity, components.ScriptComponent).?;
            // A behaviour is a package's: the template names the package.
            if (!templateOrPackageHas(&template, script.getPath())) {
                std.debug.print("template {s}: scene wants {s}, which it does not ship\n", .{ template.name, script.getPath() });
                return error.MissingTemplateFile;
            }
        }
        for (world.entitiesWith(components.AudioSource)) |entity| {
            const source = world.getComponent(entity, components.AudioSource).?;
            if (source.getClip().len == 0) continue;
            if (!templateHas(&template, source.getClip())) {
                std.debug.print("template {s}: scene wants {s}, which it does not ship\n", .{ template.name, source.getClip() });
                return error.MissingTemplateFile;
            }
        }
        // A template that reads the keyboard says so on its card, so the
        // gallery can be read without opening anything.
        if (world.entitiesWith(components.ScriptComponent).len > 0) {
            try std.testing.expect(template.controls.len > 0);
        }
    }
    // `empty` binds nothing and must not claim otherwise.
    try std.testing.expectEqualStrings("", templates.find("empty").?.controls);
}

test "a template's made sound says where it came from: its recipe makes exactly its bytes and credits.json credits it" {
    const sound_recipe = @import("../sound_design/recipe.zig");
    const sfx = @import("../sound_design/sfx.zig");
    const wave_file = @import("../sound_design/wave_file.zig");
    const synth = @import("../sound_design/synth.zig");
    var checked: usize = 0;
    for (every_template) |template| {
        for (template.files) |file| {
            const sidecar = sound_recipe.assetOf(file.path) orelse continue;
            if (!std.mem.endsWith(u8, sidecar, ".wav")) continue;
            const sound_bytes = templateBytes(&template, sidecar) orelse {
                std.debug.print("template {s}: {s} has no {s}\n", .{ template.name, file.path, sidecar });
                return error.MissingTemplateFile;
            };
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var diag: sound_recipe.Diag = .{};
            const document = try sound_recipe.parse(arena.allocator(), file.contents, &diag);
            try std.testing.expect(document.made.?.matches(sound_bytes));
            var sound = try sfx.render(arena.allocator(), document.recipe.sound.params);
            defer sound.deinit(arena.allocator());
            const remade = try wave_file.encode(arena.allocator(), 1, synth.sample_rate, sound.samples);
            try std.testing.expectEqualSlices(u8, sound_bytes, remade);
            const credits = templateBytes(&template, "credits.json") orelse return error.MissingTemplateFile;
            const record = try std.fmt.allocPrint(arena.allocator(), "\"path\": \"{s}\"", .{sidecar});
            try std.testing.expect(std.mem.indexOf(u8, credits, record) != null);
            checked += 1;
        }
    }
    // Knockabout's crates and beams knock with one (it once shipped a WAV with no recorded source).
    try std.testing.expect(templateHas(templates.find("knockabout").?, "assets/thud.wav.recipe.json"));
    try std.testing.expect(checked >= 1);
}

fn templateBytes(template: *const templates.Template, path: []const u8) ?[]const u8 {
    for (template.files) |file| {
        if (std.mem.eql(u8, file.path, path)) return file.contents;
    }
    return null;
}

test "platformer: a PlayerController, seven solid platforms, ten coins and two labels" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try loadTemplateScene(&world, &registry, "platformer");
    // 22 as it was, plus the start flag and the void that catches a fall.
    // 24 + the `Game` entity that lists the screens (docs/UI.md).
    try std.testing.expectEqual(@as(usize, 25), world.entityCount());
    try std.testing.expectEqual(@as(usize, 10), countTagged(&world, "coin"));
    // Ground + five platforms + the summit. The controller sweeps against
    // every one of them, so each needs a box Collider and nothing else does.
    try std.testing.expectEqual(@as(usize, 7), countTagged(&world, "platform"));
    for (world.entitiesWith(components.Tag)) |entity| {
        const tag = world.getComponent(entity, components.Tag).?;
        if (!std.mem.eql(u8, tag.slice(), "platform")) continue;
        const collider = world.getComponent(entity, components.Collider) orelse return error.PlatformWithoutCollider;
        try std.testing.expectEqual(components.ColliderShape.box, collider.shape);
    }

    // The player is a named entity — the coins and the camera find it by name
    // — and since Phase 10 it is a `PlayerController` on a `CharacterBody`
    // with no movement script at all: the feel is fields in the drawer.
    const player = blk: {
        for (world.entitiesWith(components.PlayerController)) |entity| {
            const name = world.getName(entity) orelse continue;
            if (std.mem.eql(u8, name, "Player")) break :blk entity;
        }
        return error.NoPlayer;
    };
    const controller = world.getComponent(player, components.PlayerController).?;
    try std.testing.expectEqual(components.PlayerControllerPreset.platformer, controller.preset);
    try std.testing.expect(controller.jump_height > 0);
    try std.testing.expect(controller.coyote_time > 0);
    try std.testing.expectEqualStrings("Horizontal", controller.getHorizontalAction());
    try std.testing.expect(world.getComponent(player, components.CharacterBody) != null);
    // A driven character is not a simulated one: `CharacterBody` replaces
    // `RigidBody`, and having both would be a mistake (docs/PHYSICS.md).
    try std.testing.expect(world.getComponent(player, components.RigidBody) == null);
    try std.testing.expect(world.getComponent(player, components.ScriptComponent) == null);

    // Two labels: the score counter and the hint the score script rewrites.
    try std.testing.expectEqual(@as(usize, 2), world.entitiesWith(components.Label).len);

    // The coin script is the `coins` package's and plays the clip its `sound`
    // field names; every coin in the scene names the one the template ships.
    // There is no AudioSource: `zigame.audio.play` is the one-shot door.
    const template = templates.find("platformer").?;
    try std.testing.expect(templateHas(template, "assets/coin.wav"));
    try std.testing.expectEqualStrings("RIFF", templateFile(template, "assets/coin.wav")[0..4]);
    try std.testing.expect(!templateHas(template, "scripts/coin.lua"));
    const coin_script = for (builtin_packages.find("coins").?.files) |file| {
        if (std.mem.eql(u8, file.path, "scripts/coin.lua")) break file.contents;
    } else return error.NoCoinScript;
    try std.testing.expect(std.mem.indexOf(u8, coin_script, "zigame.audio.play(knobs.sound)") != null);
    try std.testing.expectEqual(@as(usize, 10), std.mem.count(u8, templates.sceneOf(template).?, "\"sound\": \"assets/coin.wav\""));
    try std.testing.expectEqual(@as(usize, 0), world.entitiesWith(components.AudioSource).len);
}

test "top_down_2d: an orthographic camera looking down, three pickups and a bound counter" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try loadTemplateScene(&world, &registry, "top_down_2d");
    // 14 as it was, plus the four walls that keep the player on the plane.
    try std.testing.expectEqual(@as(usize, 18), world.entityCount());

    const cameras = world.entitiesWith(components.CameraComponent);
    try std.testing.expectEqual(@as(usize, 1), cameras.len);
    const camera = world.getComponent(cameras[0], components.CameraComponent).?;
    try std.testing.expectEqual(components.ProjectionMode.orthographic, camera.mode);
    try std.testing.expect(camera.ortho_size > 0);
    // Pitched a quarter turn down: the camera's forward (-z) ends up pointing
    // at -y, so it looks at the plane and screen-up is -z — which is why the
    // `top_down` preset negates the `Vertical` axis.
    const placement = world.getComponent(cameras[0], components.Transform).?;
    try std.testing.expect(placement.position[1] > 0);
    try std.testing.expectApproxEqAbs(@as(f32, -0.7071068), placement.rotation[0], 0.0005);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7071068), placement.rotation[3], 0.0005);

    try std.testing.expectEqual(@as(usize, 3), countTagged(&world, "pickup"));
    // The "avoid" half, all data (Phase 10): three enemies walking a path they
    // carry, and a way out that opens the next scene.
    try std.testing.expectEqual(@as(usize, 3), countTagged(&world, "enemy"));
    var patrolling: usize = 0;
    for (world.entitiesWith(components.Mover)) |entity| {
        const mover = world.getComponent(entity, components.Mover).?;
        if (mover.mode != .waypoints) continue;
        try std.testing.expect(mover.path().len >= 2);
        try std.testing.expectEqual(components.MoverLoop.ping_pong, mover.loop);
        patrolling += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), patrolling);
    const exits = world.entitiesWith(components.SceneLoader);
    try std.testing.expectEqual(@as(usize, 1), exits.len);
    const exit = world.getComponent(exits[0], components.SceneLoader).?;
    try std.testing.expectEqualStrings("scenes/win.json", exit.getScene());
    try std.testing.expect(exit.fade > 0);
    try std.testing.expectEqualStrings("player", exit.getFilterTag());
    // The player walks: a `PlayerController` on a `CharacterBody`, over a
    // ground collider, inside four walls. No movement script anywhere.
    const walkers = world.entitiesWith(components.PlayerController);
    try std.testing.expectEqual(@as(usize, 1), walkers.len);
    const controller = world.getComponent(walkers[0], components.PlayerController).?;
    try std.testing.expectEqual(components.PlayerControllerPreset.top_down, controller.preset);
    try std.testing.expect(controller.rotate_to_move);
    try std.testing.expect(world.getComponent(walkers[0], components.CharacterBody) != null);
    try std.testing.expect(world.getComponent(walkers[0], components.ScriptComponent) == null);
    // The ground and the four walls are static bodies; nothing else is.
    try std.testing.expectEqual(@as(usize, 5), world.entitiesWith(components.RigidBody).len);
    try std.testing.expectEqual(@as(usize, 5), world.entitiesWith(components.Collider).len);

    var counter_text: []const u8 = "";
    for (world.entitiesWith(components.Label)) |entity| {
        const name = world.getName(entity) orelse continue;
        if (std.mem.eql(u8, name, "Counter")) counter_text = world.getComponent(entity, components.Label).?.getText();
    }
    // The HUD is a BINDING onto the game's variables, not a line a script has
    // to keep writing (docs/PROJECT_FORMAT.md -> `Variables`).
    try std.testing.expectEqualStrings("Pickups: {coins} / {total}", counter_text);
    const variables = components.variables_mod.tableConst(&world).?;
    try std.testing.expectEqual(@as(f64, 0), variables.get("coins").?.number);
    try std.testing.expectEqual(@as(f64, 3), variables.get("total").?.number);
    for (variables.all()) |row| try std.testing.expect(row.getDescription().len > 0);

    // ...and it resolves to what the player reads.
    components.label_mod.resolveBindings(&world, null);
    for (world.entitiesWith(components.Label)) |entity| {
        const name = world.getName(entity) orelse continue;
        if (!std.mem.eql(u8, name, "Counter")) continue;
        try std.testing.expectEqualStrings("Pickups: 0 / 3", world.getComponent(entity, components.Label).?.getText());
    }
}

test "sandbox3d has a turning cube, driven by Mover rather than the old Spinner" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const template = templates.find("sandbox3d").?;
    try serialization.worldFromJson(std.testing.allocator, &world, &registry, templates.sceneOf(template).?);
    var turning_cube = false;
    for (world.entitiesWith(components.Mover)) |entity| {
        const mover = world.getComponent(entity, components.Mover).?;
        if (mover.mode != .rotate) continue;
        const renderer = world.getComponent(entity, components.MeshRenderer) orelse continue;
        if (std.mem.eql(u8, renderer.getMesh(), "cube")) turning_cube = true;
    }
    try std.testing.expect(turning_cube);
    // The template no longer ships the component `Mover` replaced.
    try std.testing.expectEqual(@as(usize, 0), world.entitiesWith(components.Spinner).len);
}

test "sandbox3d ships a sound: the coin file and the Sphere's AudioSource" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    const template = templates.find("sandbox3d").?;

    // The clip is embedded as bytes, like every other template file, so a new
    // project can play it before anything is imported or generated.
    var clip: ?templates.File = null;
    for (template.files) |file| {
        if (std.mem.eql(u8, file.path, "assets/coin.wav")) clip = file;
    }
    try std.testing.expect(clip != null);
    try std.testing.expectEqualStrings("RIFF", clip.?.contents[0..4]);
    try std.testing.expectEqualStrings("WAVE", clip.?.contents[8..12]);
    // Small enough that it costs the binary nothing to carry it.
    try std.testing.expect(clip.?.contents.len < 20 * 1024);

    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try serialization.worldFromJson(std.testing.allocator, &world, &registry, templates.sceneOf(template).?);
    var sources: usize = 0;
    for (world.entitiesWith(components.AudioSource)) |entity| {
        const source = world.getComponent(entity, components.AudioSource).?;
        try std.testing.expectEqualStrings("assets/coin.wav", source.getClip());
        try std.testing.expectEqualStrings("sfx", source.getBus());
        // Off on purpose: the sound is there to be triggered by a script or by
        // `play_sound`, not to greet the developer on every load.
        try std.testing.expect(!source.play_on_start);
        sources += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), sources);
}

test "create lays down the template, manifest, gitignore, agent files and schema; open reads it back" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub(std.testing.allocator, "MyGame");
    defer std.testing.allocator.free(dir);

    var project = try Project.createWithOptions(std.testing.allocator, dir, "sandbox3d", "My Game", .{ .git = false, .mcp_port = 5151 });
    defer project.deinit();

    try std.testing.expectEqualStrings("My Game", project.manifest().name);
    try std.testing.expectEqualStrings(@import("../version.zig").engine, project.manifest().engine);
    try std.testing.expectEqualStrings("scenes/main.json", project.defaultScenePath());
    try std.testing.expect(project.manifest().agent == null);
    try std.testing.expect(std.fs.path.isAbsolute(project.root));
    try std.testing.expect(project.exists("project.json"));
    try std.testing.expect(project.exists("scenes/main.json"));
    try std.testing.expect(project.exists(".gitignore"));
    try std.testing.expect(project.exists(".claude/CLAUDE.md"));
    try std.testing.expect(project.exists("AGENTS.md"));
    try std.testing.expect(project.exists(".mcp.json"));
    try std.testing.expect(project.exists(".zigame/schema/scene.schema.json"));
    try std.testing.expect(project.exists(".zigame/schema/components/Transform.json"));
    try std.testing.expect(project.exists(".zigame/schema/components/Spinner.json"));
    try std.testing.expect(!project.exists("nope"));

    const mcp = try project.readFile(std.testing.allocator, ".mcp.json", 4096);
    defer std.testing.allocator.free(mcp);
    try std.testing.expect(std.mem.indexOf(u8, mcp, "\"url\": \"http://127.0.0.1:5151/mcp\"") != null);
    var parsed_mcp = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, mcp, .{});
    defer parsed_mcp.deinit();
    try std.testing.expectEqualStrings("http", parsed_mcp.value.object.get("mcpServers").?.object.get("zigame").?.object.get("type").?.string);

    const guide = try project.readFile(std.testing.allocator, "AGENTS.md", 1 << 20);
    defer std.testing.allocator.free(guide);
    // The guide opens with its stamp (docs/PROJECT_FORMAT.md -> "The agent
    // guide") and its heading is the next line.
    try std.testing.expect(std.mem.startsWith(u8, guide, agent_files.begin_prefix));
    try std.testing.expect(std.mem.indexOf(u8, guide, "-->\n# My Game ") != null);
    try std.testing.expect(std.mem.indexOf(u8, guide, "get_schema") != null);
    try std.testing.expect(std.mem.indexOf(u8, guide, "`screenshot`") != null);
    try std.testing.expect(std.mem.indexOf(u8, guide, "`checkpoint`") != null);
    try std.testing.expect(std.mem.indexOf(u8, guide, " Spinner") != null);
    // The port is in .mcp.json (above) and never in the committed guide, so a
    // port that moves leaves it as it is (agent_guide_tests).
    try std.testing.expect(std.mem.indexOf(u8, guide, "5151") == null);
    // The persistence rules: live edits need a checkpoint (or save_scene) to reach disk.
    try std.testing.expect(std.mem.indexOf(u8, guide, "## How changes persist") != null);
    try std.testing.expect(std.mem.indexOf(u8, guide, "Nothing is on disk until `save_scene` or `checkpoint` writes it.") != null);
    try std.testing.expect(std.mem.indexOf(u8, guide, "`checkpoint` (saves the open scene, then commits)") != null);
    try std.testing.expect(std.mem.indexOf(u8, guide, "Never hand-edit a scene file") != null);
    // Several scenes: the agent reads how a persistent scene and its
    // levels are laid out before it makes one.
    try std.testing.expect(std.mem.indexOf(u8, guide, "## Several scenes") != null);
    try std.testing.expect(std.mem.indexOf(u8, guide, "`{\"scenes\":[{\"path\":\"scenes/level1.json\"}]}`") != null);
    try std.testing.expect(project.exists(".zigame/SCRIPTING.md"));
    const reference = try project.readFile(std.testing.allocator, ".zigame/SCRIPTING.md", 1 << 20);
    defer std.testing.allocator.free(reference);
    try std.testing.expect(std.mem.startsWith(u8, reference, "# Scripting (Lua 5.4)"));
    const claude = try project.readFile(std.testing.allocator, ".claude/CLAUDE.md", 1 << 20);
    defer std.testing.allocator.free(claude);
    try std.testing.expectEqualStrings(guide, claude);

    const gitignore = try project.readFile(std.testing.allocator, ".gitignore", 4096);
    defer std.testing.allocator.free(gitignore);
    try std.testing.expect(std.mem.indexOf(u8, gitignore, ".zigame/") != null);
    // The agent's own Python helpers (design/build_levels.py) leave caches a
    // checkpoint would otherwise commit (run 6).
    try std.testing.expect(std.mem.indexOf(u8, gitignore, "\n__pycache__/\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, gitignore, "\n*.pyc\n") != null);
    // A measurement of one computer is no part of a project.
    try std.testing.expect(std.mem.indexOf(u8, gitignore, "\n*.replay.perf.json\n") != null);

    // Re-open from the same directory and from a relative form of it.
    var reopened = try Project.open(std.testing.allocator, dir);
    defer reopened.deinit();
    try std.testing.expectEqualStrings(project.root, reopened.root);
    try std.testing.expectEqualStrings("My Game", reopened.manifest().name);

    // The template's scene loads through the project.
    var registry = try builtinRegistry();
    defer registry.deinit();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const scene_path = try project.resolve(std.testing.allocator, project.defaultScenePath());
    defer std.testing.allocator.free(scene_path);
    try serialization.loadScene(std.testing.allocator, &world, &registry, scene_path);
    // Camera, Sun, Ground, Cube, Sphere, HUD, Environment, Crate.
    try std.testing.expectEqual(@as(usize, 8), world.entityCount());

    // Creating again over an existing project is refused.
    try std.testing.expectError(error.AlreadyExists, Project.createWithOptions(std.testing.allocator, dir, "empty", "Again", .{ .git = false }));
    try std.testing.expectError(error.UnknownTemplate, Project.createWithOptions(std.testing.allocator, dir, "bogus", "Again", .{ .git = false }));
}

test "open rejects folders without a manifest and invalid manifests" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try std.testing.expectError(error.NotAProject, Project.open(std.testing.allocator, sandbox.path()));
    try std.testing.expectError(error.FileNotFound, Project.open(std.testing.allocator, "this/does/not/exist"));

    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project.json", .data = "{\"engine\": 3}" });
    try std.testing.expectError(error.InvalidManifest, Project.open(std.testing.allocator, sandbox.path()));
}

test "a project.json nested past 64 levels is refused at open, and a deep settings value too" {
    // An unknown key is ignored on parse, but every settings edit re-encodes the
    // whole document — and std.json.Stringify panics at depth 257.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(std.testing.allocator, sandbox.path(), "empty", "Deep", .{ .git = false });
    defer project.deinit();
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(std.testing.allocator);
    try deep.appendNTimes(std.testing.allocator, '[', 300);
    try deep.appendNTimes(std.testing.allocator, ']', 300);
    // Through the edit door: refused, the file untouched.
    try std.testing.expectError(error.InvalidManifestKey, project.setManifestKey(std.testing.allocator, "junk", deep.items));
    // Through the file: refused at open, with a line to fix.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    try text.appendSlice(std.testing.allocator, "{\"name\": \"Deep\", \"engine\": \"0.1.0\", \"junk\": ");
    try text.appendSlice(std.testing.allocator, deep.items);
    try text.appendSlice(std.testing.allocator, "}");
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project.json", .data = text.items });
    try std.testing.expectError(error.InvalidManifest, Project.open(std.testing.allocator, sandbox.path()));
    const problem = (try manifest_mod.diagnose(std.testing.allocator, text.items)) orelse return error.TestExpectedProblem;
    defer std.testing.allocator.free(problem.message);
    try std.testing.expect(std.mem.indexOf(u8, problem.message, "64") != null);
}

test "a setting of a project.json that says a key twice is not written, and the log names the key and its lines" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const text = "{\n  \"//\": \"the game\",\n  \"name\": \"Two comments\",\n  \"their_own\": { \"a\": [ { \"b\": 1 } ] },\n  \"//\": \"and more of it\"\n}\n";
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project.json", .data = text });
    var project = try Project.open(std.testing.allocator, sandbox.path());
    defer project.deinit();
    var line: [512]u8 = undefined;
    _ = log.last.take(&line);
    try std.testing.expectError(error.InvalidManifest, project.setManifestKey(std.testing.allocator, "author", "\"Ada\""));
    const said = log.last.take(&line);
    try std.testing.expect(std.mem.indexOf(u8, said, "project.json says \"//\" twice, on lines 2 and 5") != null);
    try std.testing.expectError(error.InvalidManifest, project.setFont(std.testing.allocator, "title", "assets/title.ttf"));
    try std.testing.expect(std.mem.indexOf(u8, log.last.take(&line), "\"//\" twice") != null);
    const after = try project.readFile(std.testing.allocator, "project.json", manifest_mod.max_bytes);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(text, after);

    const deeper = (try manifest_mod.repeatedKey(std.testing.allocator, "{\"a\": [1, {\n\"b\": 1, \"c\": {},\n\"b\": 2}]}")).?;
    defer std.testing.allocator.free(deeper);
    try std.testing.expectEqualStrings("\"b\" twice, on lines 2 and 3", deeper);
    try std.testing.expect(try manifest_mod.repeatedKey(std.testing.allocator, "{\"a\": {\"b\": 1}, \"b\": {\"a\": 1}}") == null);
    try std.testing.expect(try manifest_mod.repeatedKey(std.testing.allocator, "no JSON") == null);
}

test "creating a project writes nothing outside it: every template path is safe" {
    // `Project.create` writes each template file with `writeUnder`, which used
    // to join the path in blindly — a template entry of `../evil.txt` (or an
    // absolute path) would have been written outside the new project folder.
    // `resolve` rejects exactly that for every read and write AFTER creation;
    // creation now applies the same rule.
    try std.testing.expect(project_mod.isSafeRelativePath("scenes/main.json"));
    try std.testing.expect(project_mod.isSafeRelativePath("scenes\\main.json"));
    try std.testing.expect(project_mod.isSafeRelativePath("./a/b.lua"));
    try std.testing.expect(!project_mod.isSafeRelativePath("../evil.txt"));
    try std.testing.expect(!project_mod.isSafeRelativePath("scenes/../../evil.txt"));
    try std.testing.expect(!project_mod.isSafeRelativePath("scenes\\..\\..\\evil.txt"));
    try std.testing.expect(!project_mod.isSafeRelativePath(""));
    try std.testing.expect(!project_mod.isSafeRelativePath("."));
    try std.testing.expect(!project_mod.isSafeRelativePath("/etc/passwd"));
    try std.testing.expect(!project_mod.isSafeRelativePath("C:\\Windows\\x"));

    // And no shipped template can trip it.
    for (every_template) |template| {
        for (template.files) |file| {
            if (!project_mod.isSafeRelativePath(file.path)) {
                std.debug.print("template {s} ships an unsafe path: {s}\n", .{ template.name, file.path });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "resolve keeps paths under the root" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub(std.testing.allocator, "Res");
    defer std.testing.allocator.free(dir);
    var project = try Project.createWithOptions(std.testing.allocator, dir, "empty", "Res", .{ .git = false });
    defer project.deinit();

    const expected = try std.fs.path.join(std.testing.allocator, &.{ project.root, "scenes", "main.json" });
    defer std.testing.allocator.free(expected);
    for ([_][]const u8{ "scenes/main.json", "./scenes/main.json", "scenes\\main.json", "scenes//main.json" }) |rel| {
        const resolved = try project.resolve(std.testing.allocator, rel);
        defer std.testing.allocator.free(resolved);
        try std.testing.expectEqualStrings(expected, resolved);
    }
    const root_again = try project.resolve(std.testing.allocator, "");
    defer std.testing.allocator.free(root_again);
    try std.testing.expectEqualStrings(project.root, root_again);

    const absolute_inside = try project.resolve(std.testing.allocator, expected);
    defer std.testing.allocator.free(absolute_inside);
    try std.testing.expectEqualStrings(expected, absolute_inside);

    try std.testing.expectError(error.PathEscapesProject, project.resolve(std.testing.allocator, "../secrets"));
    try std.testing.expectError(error.PathEscapesProject, project.resolve(std.testing.allocator, "scenes/../../x"));
    try std.testing.expectError(error.PathEscapesProject, project.resolve(std.testing.allocator, sandbox.path()));
}

test "an absolute path under the root that climbs back out with .. is refused" {
    // An absolute path is accepted when it starts with the root — and
    // `<root>/../secret.json` does. A scene, a prefab or a Screens row naming
    // one read the file next to the project (every reader of a path a file
    // wrote goes through `resolve`).
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub(std.testing.allocator, "Abs");
    defer std.testing.allocator.free(dir);
    var project = try Project.createWithOptions(std.testing.allocator, dir, "empty", "Abs", .{ .git = false });
    defer project.deinit();
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "secret.json", .data = "{\"zigame_scene\": 1, \"entities\": []}" });

    for ([_][]const u8{ "/../secret.json", "\\..\\secret.json", "/scenes/../../secret.json" }) |tail| {
        const climbing = try std.mem.concat(std.testing.allocator, u8, &.{ project.root, tail });
        defer std.testing.allocator.free(climbing);
        if (project.resolve(std.testing.allocator, climbing)) |resolved| {
            defer std.testing.allocator.free(resolved);
            std.debug.print("\nresolve kept \"{s}\"\n", .{climbing});
            return error.TestExpectedError;
        } else |err| try std.testing.expectEqual(error.PathEscapesProject, err);
        try std.testing.expect(!project.exists(climbing));
    }
}

test "manifest encode omits a null agent and parse accepts unknown keys" {
    const json = try manifest_mod.encode(std.testing.allocator, .{ .name = "X" });
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"agent\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"default_scene\": \"scenes/main.json\"") != null);

    var parsed = try manifest_mod.parse(std.testing.allocator, "{\"name\":\"Y\",\"agent\":{\"allow\":[\"a\",\"b\"]},\"future\":1}");
    defer parsed.deinit();
    try std.testing.expectEqualStrings("Y", parsed.value.name);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.agent.?.allow.len);
    try std.testing.expectEqualStrings("b", parsed.value.agent.?.allow[1]);
}

fn hasWarning(diagnostics: []const validate.Diagnostic, fragment: []const u8) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity == .warn and std.mem.indexOf(u8, diagnostic.message, fragment) != null) return true;
    }
    return false;
}

fn hasError(diagnostics: []const validate.Diagnostic, fragment: []const u8) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity == .err and std.mem.indexOf(u8, diagnostic.message, fragment) != null) return true;
    }
    return false;
}

test "every template creates a project that validates clean" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    // `check` reports a missing script or a missing clip as an error, so this
    // is what proves every file a template's scene names actually lands on
    // disk — the embedded list and the scene agreeing is not enough.
    for (every_template) |template| {
        const dir = try sandbox.sub(std.testing.allocator, template.name);
        defer std.testing.allocator.free(dir);
        var project = try Project.createWithOptions(std.testing.allocator, dir, template.name, "Check", .{ .git = false });
        defer project.deinit();
        // `check` reads a Script field's value as a field (the packages'
        // scripts declare them), exactly as the editor's session does.
        var fields: fields_registry.FieldsRegistry = undefined;
        try fields.init(std.testing.allocator, dir);
        defer fields.deinit();
        _ = &registry;
        const diagnostics = try validate.validateProject(std.testing.allocator, &project, &fields.registry);
        defer validate.freeDiagnostics(std.testing.allocator, diagnostics);
        for (diagnostics) |diagnostic| {
            std.debug.print("template {s}: unexpected: {s}\n", .{ template.name, diagnostic.message });
        }
        try std.testing.expectEqual(@as(usize, 0), diagnostics.len);
        try std.testing.expect(validate.isOk(diagnostics));
        // Every file the template lists is on disk, byte for byte.
        for (template.files) |file| {
            if (std.mem.eql(u8, file.path, manifest_mod.file_name)) continue; // rewritten with the project's name
            const written = try project.readFile(std.testing.allocator, file.path, 1 << 20);
            defer std.testing.allocator.free(written);
            try std.testing.expectEqualSlices(u8, file.contents, written);
        }
        // …and so is every file of every package it names, pinned in project.json.
        for (template.packages) |name| {
            const package = builtin_packages.find(name).?;
            for (package.files) |file| {
                var path_buffer: [256]u8 = undefined;
                const rel = try std.fmt.bufPrint(&path_buffer, "packages/{s}/{s}", .{ name, file.path });
                const written = try project.readFile(std.testing.allocator, rel, 1 << 20);
                defer std.testing.allocator.free(written);
                try std.testing.expectEqualSlices(u8, file.contents, written);
            }
            const manifest = try project.readFile(std.testing.allocator, manifest_mod.file_name, manifest_mod.max_bytes);
            defer std.testing.allocator.free(manifest);
            var url_buffer: [96]u8 = undefined;
            try std.testing.expect(std.mem.indexOf(u8, manifest, try std.fmt.bufPrint(&url_buffer, "\"url\": \"zigame:{s}\"", .{name})) != null);
        }
    }
}

test "a fresh template project validates clean; broken files are reported with paths" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub(std.testing.allocator, "Check");
    defer std.testing.allocator.free(dir);
    var project = try Project.createWithOptions(std.testing.allocator, dir, "sandbox3d", "Check", .{ .git = false });
    defer project.deinit();

    {
        const diagnostics = try validate.validateProject(std.testing.allocator, &project, &registry);
        defer validate.freeDiagnostics(std.testing.allocator, diagnostics);
        for (diagnostics) |diagnostic| std.debug.print("unexpected: {s}\n", .{diagnostic.message});
        try std.testing.expectEqual(@as(usize, 0), diagnostics.len);
        try std.testing.expect(validate.isOk(diagnostics));
    }

    // A scene with a missing mesh asset, a missing script, and no camera.
    try project.writeFile("scenes/broken.json",
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 0, "name": "Rock", "components": {"Transform": {}, "MeshRenderer": {"mesh": "rock.glb"}, "Script": {"path": "scripts/rock.lua"}}},
        \\  {"id": 1, "components": {"MeshRenderer": {"mesh": "cube"}}}
        \\]}
    );
    // A scene that is not JSON at all.
    try project.writeFile("scenes/syntax.json", "{\n  \"zigame_scene\": 1,\n  \"entities\": [}\n");
    // A scene with a semantic error.
    try project.writeFile("scenes/semantic.json", "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"components\": {\"Camera\": {\"fov\": 500}}}]}");

    const diagnostics = try validate.validateProject(std.testing.allocator, &project, &registry);
    defer validate.freeDiagnostics(std.testing.allocator, diagnostics);
    try std.testing.expect(!validate.isOk(diagnostics));
    try std.testing.expect(hasError(diagnostics, "mesh \"rock.glb\""));
    try std.testing.expect(hasError(diagnostics, "script \"scripts/rock.lua\""));
    try std.testing.expect(hasError(diagnostics, "invalid JSON"));
    try std.testing.expect(hasError(diagnostics, "between 1 and 179"));

    var syntax_line: ?u32 = null;
    var warned_no_camera = false;
    var warned_no_transform = false;
    for (diagnostics) |diagnostic| {
        try std.testing.expect(diagnostic.path != null);
        if (std.mem.eql(u8, diagnostic.path.?, "scenes/syntax.json")) syntax_line = diagnostic.line;
        if (std.mem.eql(u8, diagnostic.path.?, "scenes/broken.json")) {
            if (std.mem.indexOf(u8, diagnostic.message, "no Camera") != null) warned_no_camera = true;
            if (std.mem.indexOf(u8, diagnostic.message, "without a Transform") != null) warned_no_transform = true;
        }
    }
    try std.testing.expectEqual(@as(?u32, 3), syntax_line);
    try std.testing.expect(warned_no_camera);
    try std.testing.expect(warned_no_transform);

    // The asset appears (a real GLB): the mesh error goes away.
    const rock = try fixtures.cubeGlb(std.testing.allocator);
    defer std.testing.allocator.free(rock);
    try project.writeFile("assets/rock.glb", rock);
    try project.writeFile("scripts/rock.lua", "-- rock");
    const after = try validate.validateProject(std.testing.allocator, &project, &registry);
    defer validate.freeDiagnostics(std.testing.allocator, after);
    try std.testing.expect(!hasError(after, "mesh \"rock.glb\""));
    try std.testing.expect(!hasError(after, "script \"scripts/rock.lua\""));
}

test "check warns about a prompts.json the chat cannot use, and says nothing about a good one or none" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub(std.testing.allocator, "Prompts");
    defer std.testing.allocator.free(dir);
    var project = try Project.createWithOptions(std.testing.allocator, dir, "platformer", "Prompts", .{ .git = false });
    defer project.deinit();
    // The platformer's coins keep their knobs as package Script fields.
    var fields: fields_registry.FieldsRegistry = undefined;
    try fields.init(std.testing.allocator, dir);
    defer fields.deinit();
    const registry = &fields.registry;

    // The template's own three: silent (the "validates clean" tests hold that
    // for every template too).
    {
        const diagnostics = try validate.validateProject(std.testing.allocator, &project, registry);
        defer validate.freeDiagnostics(std.testing.allocator, diagnostics);
        try std.testing.expect(!hasMessage(diagnostics, "prompt"));
    }
    // A blank entry and a file that is not one: each a warning, never an error
    // — the chat only loses its chips.
    try project.writeFile("prompts.json", "{\"prompts\": [\"Make it rain\", \"  \"]}");
    {
        const diagnostics = try validate.validateProject(std.testing.allocator, &project, registry);
        defer validate.freeDiagnostics(std.testing.allocator, diagnostics);
        try std.testing.expect(hasMessage(diagnostics, "prompt 2 is blank"));
        try std.testing.expect(validate.isOk(diagnostics));
    }
    try project.writeFile("prompts.json", "[\"a list is not a prompts file\"]");
    {
        const diagnostics = try validate.validateProject(std.testing.allocator, &project, registry);
        defer validate.freeDiagnostics(std.testing.allocator, diagnostics);
        try std.testing.expect(hasMessage(diagnostics, "not a prompts file"));
        try std.testing.expect(validate.isOk(diagnostics));
    }
}

/// Whether any diagnostic's message contains `needle`, whatever its severity.
fn hasMessage(diagnostics: []const validate.Diagnostic, needle: []const u8) bool {
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, needle) != null) return true;
    }
    return false;
}

test "manifest problems are diagnosed" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project.json", .data = "{\"name\": \"\", \"engine\": \"9.9.9\", \"default_scene\": \"scenes/missing.json\"}" });
    var project = try Project.open(std.testing.allocator, sandbox.path());
    defer project.deinit();
    const diagnostics = try validate.validateProject(std.testing.allocator, &project, &registry);
    defer validate.freeDiagnostics(std.testing.allocator, diagnostics);
    try std.testing.expect(hasError(diagnostics, "\"name\" is empty"));
    try std.testing.expect(hasError(diagnostics, "does not exist"));
    var warned_engine = false;
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity == .warn and std.mem.indexOf(u8, diagnostic.message, "9.9.9") != null) warned_engine = true;
    }
    try std.testing.expect(warned_engine);
}

test "create with git makes the first commit when git is installed" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub(std.testing.allocator, "Git");
    defer std.testing.allocator.free(dir);
    var project = try Project.create(std.testing.allocator, dir, "empty", "Git");
    defer project.deinit();

    if (!project.exists(".git")) return error.SkipZigTest; // git not installed here
    try project.git(&.{ "rev-parse", "--verify", "HEAD" });
    // The engine cache is ignored: git sees a clean tree right after creation.
    try project.git(&.{ "diff", "--quiet", "--exit-code" });
    try std.testing.expectError(error.GitFailed, project.git(&.{ "rev-parse", "--verify", "no-such-ref" }));
}

test "renderMcpJson is valid JSON with the port" {
    const json = try agent_files.renderMcpJson(std.testing.allocator, 4242);
    defer std.testing.allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const url = parsed.value.object.get("mcpServers").?.object.get("zigame").?.object.get("url").?.string;
    try std.testing.expectEqualStrings("http://127.0.0.1:4242/mcp", url);
}

test "asset references must exist and parse: glTF meshes, #Node selectors, PNG materials" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub(std.testing.allocator, "Assets");
    defer std.testing.allocator.free(dir);
    var project = try Project.createWithOptions(std.testing.allocator, dir, "empty", "Assets", .{ .git = false });
    defer project.deinit();

    const cube = try fixtures.cubeGlb(std.testing.allocator);
    defer std.testing.allocator.free(cube);
    try project.writeFile("assets/cube.glb", cube);
    const two = try fixtures.twoNodeGltf(std.testing.allocator);
    defer std.testing.allocator.free(two);
    try project.writeFile("assets/two.gltf", two);
    const checker = try fixtures.checkerPng(std.testing.allocator, 2, 2, .{ 255, 255, 255, 255 }, .{ 0, 0, 0, 255 });
    defer std.testing.allocator.free(checker);
    try project.writeFile("assets/checker.png", checker);
    try project.writeFile("assets/broken.glb", "glTF\x02\x00\x00\x00\xff\xff\xff\xff");
    try project.writeFile("assets/notpng.png", "definitely not a png");
    const photo = for (@import("fuzz_corpus").seedsOf("jpeg")) |seed| {
        if (std.mem.eql(u8, seed.name, "420-35x27.jpg")) break seed.bytes;
    } else unreachable;
    try project.writeFile("assets/photo.jpg", photo);
    try project.writeFile("assets/half.jpeg", photo[0 .. photo.len - 60]);
    const wide_pixels = try std.testing.allocator.alloc(u8, 9000 * 4 * 4);
    defer std.testing.allocator.free(wide_pixels);
    @memset(wide_pixels, 90);
    const wide = try @import("../image/png.zig").encodeRgba(std.testing.allocator, 9000, 4, wide_pixels);
    defer std.testing.allocator.free(wide);
    try project.writeFile("assets/wide.png", wide);

    try project.writeFile("scenes/main.json",
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 0, "components": {"Transform": {}, "Camera": {}}},
        \\  {"id": 1, "name": "Crate", "components": {"Transform": {}, "MeshRenderer": {"mesh": "assets/cube.glb", "material": "assets/checker.png"}}},
        \\  {"id": 2, "name": "Right", "components": {"Transform": {}, "MeshRenderer": {"mesh": "two.gltf#Right"}}},
        \\  {"id": 3, "name": "Nope", "components": {"Transform": {}, "MeshRenderer": {"mesh": "assets/two.gltf#Nope"}}},
        \\  {"id": 4, "name": "Broken", "components": {"Transform": {}, "MeshRenderer": {"mesh": "assets/broken.glb"}}},
        \\  {"id": 5, "name": "BadTex", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube", "material": "assets/notpng.png"}}},
        \\  {"id": 6, "name": "MissingTex", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube", "material": "assets/missing.png"}}},
        \\  {"id": 7, "name": "Escape", "components": {"Transform": {}, "MeshRenderer": {"mesh": "assets/../cube.glb"}}},
        \\  {"id": 8, "name": "Photo", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube", "material": "assets/photo.jpg"}}},
        \\  {"id": 9, "name": "HalfPhoto", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube", "material": "assets/half.jpeg"}}},
        \\  {"id": 10, "name": "Wide", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube", "material": "assets/wide.png"}}}
        \\]}
    );
    const diagnostics = try validate.validateProject(std.testing.allocator, &project, &registry);
    defer validate.freeDiagnostics(std.testing.allocator, diagnostics);
    try std.testing.expect(!validate.isOk(diagnostics));
    // The good references raise nothing.
    for (diagnostics) |diagnostic| {
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "\"Crate\"") == null);
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "\"Right\"") == null);
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "\"Photo\"") == null);
    }
    try std.testing.expect(hasError(diagnostics, "has no node named \"Nope\""));
    try std.testing.expect(hasError(diagnostics, "mesh \"assets/broken.glb\": GLB"));
    try std.testing.expect(hasError(diagnostics, "assets/notpng.png is not a PNG or JPEG file"));
    try std.testing.expect(hasError(diagnostics, "assets/half.jpeg is a JPEG that is cut short"));
    // Drawn, from a smaller copy: a warning and no more.
    try std.testing.expect(hasWarning(diagnostics, "assets/wide.png: 9000x4 pixels are more than a texture holds (8192 on a side), so it is drawn from a copy of 4500x2"));
    try std.testing.expect(hasError(diagnostics, "assets/missing.png does not exist"));
    try std.testing.expect(hasError(diagnostics, "leaves the project"));
}

test "check reports a model whose external file leaves its folder, naming the URI" {
    // docs/ASSETS.md -> "External files": a model reads files inside its own
    // folder and nothing else. `secret.bin` sits NEXT TO the project — a
    // perfectly good buffer the model used to load from there.
    var registry = try builtinRegistry();
    defer registry.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub(std.testing.allocator, "Escape");
    defer std.testing.allocator.free(dir);
    var project = try Project.createWithOptions(std.testing.allocator, dir, "empty", "Escape", .{ .git = false });
    defer project.deinit();

    var bin: [36]u8 = undefined;
    for ([9]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 }, 0..) |value, index| std.mem.writeInt(u32, bin[index * 4 ..][0..4], @bitCast(value), .little);
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "secret.bin", .data = &bin });
    const model =
        \\{"asset":{"version":"2.0"},
        \\"buffers":[{"byteLength":36,"uri":"URI"}],
        \\"bufferViews":[{"buffer":0,"byteLength":36}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],
        \\"nodes":[{"mesh":0}]}
    ;
    const plain = try std.mem.replaceOwned(u8, std.testing.allocator, model, "URI", "../../../secret.bin");
    defer std.testing.allocator.free(plain);
    try project.writeFile("assets/models/plain.gltf", plain);
    const encoded = try std.mem.replaceOwned(u8, std.testing.allocator, model, "URI", "%2e%2e/%2e%2e/%2e%2e/secret.bin");
    defer std.testing.allocator.free(encoded);
    try project.writeFile("assets/models/encoded.gltf", encoded);
    try project.writeFile("scenes/main.json",
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 0, "components": {"Transform": {}, "Camera": {}}},
        \\  {"id": 1, "name": "Plain", "components": {"Transform": {}, "MeshRenderer": {"mesh": "assets/models/plain.gltf"}}},
        \\  {"id": 2, "name": "Encoded", "components": {"Transform": {}, "MeshRenderer": {"mesh": "assets/models/encoded.gltf"}}}
        \\]}
    );
    const diagnostics = try validate.validateProject(std.testing.allocator, &project, &registry);
    defer validate.freeDiagnostics(std.testing.allocator, diagnostics);
    try std.testing.expect(hasError(diagnostics, "uri \"../../../secret.bin\" climbs out of the model's folder"));
    try std.testing.expect(hasError(diagnostics, "uri \"%2e%2e/%2e%2e/%2e%2e/secret.bin\" climbs out of the model's folder"));
}

test "a missing or malformed audio clip is a check diagnostic" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub(std.testing.allocator, "Audio");
    defer std.testing.allocator.free(dir);
    var project = try Project.create(std.testing.allocator, dir, "empty", "Audio");
    defer project.deinit();
    try project.writeFile("assets/blip.wav", "RIFF....WAVEfmt ");
    try project.writeFile("assets/hum.mp3", "not compiled in");

    try project.writeFile("scenes/main.json",
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 0, "components": {"Transform": {}, "Camera": {}, "AudioListener": {}}},
        \\  {"id": 1, "name": "Good", "components": {"Transform": {}, "AudioSource": {"clip": "assets/blip.wav"}}},
        \\  {"id": 2, "name": "Missing", "components": {"AudioSource": {"clip": "assets/nope.wav"}}},
        \\  {"id": 3, "name": "Escape", "components": {"AudioSource": {"clip": "../outside.wav"}}},
        \\  {"id": 4, "name": "Mp3", "components": {"AudioSource": {"clip": "assets/hum.mp3"}}},
        \\  {"id": 5, "name": "Floating", "components": {"AudioSource": {"clip": "assets/blip.wav", "spatial": true}}}
        \\]}
    );
    const diagnostics = try validate.validateProject(std.testing.allocator, &project, &registry);
    defer validate.freeDiagnostics(std.testing.allocator, diagnostics);
    // The clip that is really there raises nothing.
    for (diagnostics) |diagnostic| {
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "\"Good\"") == null);
    }
    try std.testing.expect(hasError(diagnostics, "clip \"assets/nope.wav\" does not exist"));
    try std.testing.expect(hasError(diagnostics, "leaves the project"));
    try std.testing.expect(hasWarning(diagnostics, "is not a .wav or .ogg file"));
    try std.testing.expect(hasWarning(diagnostics, "heard from the origin"));
}

test "check validates every binding of the input map against the real vocabulary" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub(std.testing.allocator, "Input");
    defer std.testing.allocator.free(dir);
    var project = try Project.create(std.testing.allocator, dir, "empty", "Input");
    defer project.deinit();

    try project.writeFile("project.json",
        \\{ "name": "Input", "engine": "0.1.0", "default_scene": "scenes/main.json",
        \\  "input": {
        \\    "Horizontal": { "kind": "axis", "keys": ["D"], "negative_keys": ["A"], "axes": ["leftx"] },
        \\    "leftx":   { "keys": ["Q"] },
        \\    "wobbly":  { "kind": "axis", "keys": ["R"], "dead_zone": 4 },
        \\    "typo":    { "buttons": ["triangle"], "axes": ["leftz"], "mouse": ["scroll"] },
        \\    "nothing": {}
        \\  } }
        \\
    );
    try project.reloadManifest(std.testing.allocator);
    const diagnostics = try validate.validateProject(std.testing.allocator, &project, &registry);
    defer validate.freeDiagnostics(std.testing.allocator, diagnostics);

    // An action named after a stick would overwrite the stick it reads.
    try std.testing.expect(hasError(diagnostics, "may not be named after a stick"));
    try std.testing.expect(hasError(diagnostics, "dead_zone is 0 to just under 1"));
    try std.testing.expect(hasError(diagnostics, "no gamepad button called \"triangle\""));
    try std.testing.expect(hasError(diagnostics, "no axis called \"leftz\""));
    try std.testing.expect(hasError(diagnostics, "no mouse button called \"scroll\""));
    try std.testing.expect(hasWarning(diagnostics, "\"nothing\" has nothing bound to it"));
    try std.testing.expect(hasWarning(diagnostics, "\"wobbly\" is an axis with no stick"));
    // …and the one that is right raises nothing at all.
    for (diagnostics) |diagnostic| {
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "\"Horizontal\"") == null);
    }
}

test "check says what is wrong with a keyboard split into hands: a shared key, a hand with no join key, a join action nothing binds, and one player" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub(std.testing.allocator, "Hands");
    defer std.testing.allocator.free(dir);
    var project = try Project.create(std.testing.allocator, dir, "empty", "Hands");
    defer project.deinit();

    try project.writeFile("project.json",
        \\{ "name": "Hands", "engine": "0.1.0", "default_scene": "scenes/main.json",
        \\  "input": {
        \\    "local_players": 1,
        \\    "keyboard_hands": ["p1_", "p2_", "p3_"],
        \\    "join_actions": ["light", "taunt"],
        \\    "p1_light": { "keys": ["F"] },
        \\    "p1_left":  { "keys": ["A"] },
        \\    "p2_light": { "keys": ["J"] },
        \\    "p2_left":  { "keys": ["A"] },
        \\    "p3_left":  { "keys": ["Left"] }
        \\  } }
        \\
    );
    try project.reloadManifest(std.testing.allocator);
    const diagnostics = try validate.validateProject(std.testing.allocator, &project, &registry);
    defer validate.freeDiagnostics(std.testing.allocator, diagnostics);

    try std.testing.expect(hasWarning(diagnostics, "the key A is also Hand 1's (\"p1_\")"));
    try std.testing.expect(hasWarning(diagnostics, "\"p3_\": none of its keys takes a seat"));
    try std.testing.expect(hasWarning(diagnostics, "input.join_actions names \"taunt\""));
    try std.testing.expect(hasWarning(diagnostics, "only 1 plays at this machine"));
    try std.testing.expect(!hasWarning(diagnostics, "input.join_actions names \"light\""));

    try project.writeFile("project.json",
        \\{ "name": "Hands", "engine": "0.1.0", "default_scene": "scenes/main.json",
        \\  "input": { "keyboard_hands": ["p1_", "p1_"], "join_actions": [] } }
        \\
    );
    try project.reloadManifest(std.testing.allocator);
    const broken = try validate.validateProject(std.testing.allocator, &project, &registry);
    defer validate.freeDiagnostics(std.testing.allocator, broken);
    try std.testing.expect(hasError(broken, "input.keyboard_hands is up to"));
    try std.testing.expect(hasError(broken, "input.join_actions is 1 to"));
}

// (pads2 had made it 64).
test "check takes a project of 200 actions, every one of them, with nothing to say about room" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub(std.testing.allocator, "Full");
    defer std.testing.allocator.free(dir);
    var project = try Project.create(std.testing.allocator, dir, "empty", "Full");
    defer project.deinit();

    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try text.writer.writeAll("{ \"name\": \"Full\", \"engine\": \"0.1.0\", \"default_scene\": \"scenes/main.json\", \"input\": {");
    for (0..200) |index| {
        if (index > 0) try text.writer.writeByte(',');
        try text.writer.print("\"act{d}\": {{\"keys\": [\"Key {d}\"]}}", .{ index, index });
    }
    try text.writer.writeAll("} }");
    try project.writeFile("project.json", text.written());
    try project.reloadManifest(std.testing.allocator);
    const diagnostics = try validate.validateProject(std.testing.allocator, &project, &registry);
    defer validate.freeDiagnostics(std.testing.allocator, diagnostics);
    try std.testing.expect(!hasError(diagnostics, "input"));
    try std.testing.expect(!hasError(diagnostics, "room"));
}

test "check says what of web.touch the page would skip, as warnings: the game still plays" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub(std.testing.allocator, "Touch");
    defer std.testing.allocator.free(dir);
    var project = try Project.create(std.testing.allocator, dir, "empty", "Touch");
    defer project.deinit();

    try project.writeFile("project.json",
        \\{ "name": "Touch", "engine": "0.1.0", "default_scene": "scenes/main.json",
        \\  "web": { "touch": { "stick": "diagonal", "buttons": ["jump", "nope"] } } }
        \\
    );
    try project.reloadManifest(std.testing.allocator);
    const diagnostics = try validate.validateProject(std.testing.allocator, &project, &registry);
    defer validate.freeDiagnostics(std.testing.allocator, diagnostics);
    try std.testing.expect(hasWarning(diagnostics, "web.touch.stick \"diagonal\" is not a stick"));
    try std.testing.expect(hasWarning(diagnostics, "names \"nope\", which is not an action in the input map"));
    for (diagnostics) |diagnostic| {
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "\"jump\"") == null);
    }
}

test "check says when a row emits an event with a longer name than an event keeps" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub(std.testing.allocator, "Events");
    defer std.testing.allocator.free(dir);
    var project = try Project.create(std.testing.allocator, dir, "empty", "Events");
    defer project.deinit();
    try project.writeFile("scenes/main.json",
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 0, "name": "Bell", "components": {"Transform": {}, "Timer": {"reactions": [
        \\    {"on": "timer", "do": "emit_event", "target": "the_bell_of_the_tower_has_rung"},
        \\    {"on": "timer", "do": "emit_event", "target": "the_bell_of_the_old_tower_has_rung"}]}}}
        \\]}
    );
    const diagnostics = try validate.validateProject(std.testing.allocator, &project, &registry);
    defer validate.freeDiagnostics(std.testing.allocator, diagnostics);
    try std.testing.expect(hasWarning(diagnostics, "emits \"the_bell_of_the_old_tower_has_rung\", and an event keeps 31 bytes of its name (\"the_bell_of_the_old_tower_has_r\")"));
    for (diagnostics) |diagnostic| try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "\"the_bell_of_the_tower") == null);
}

test "check names a script that reads a raw key instead of an action" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub(std.testing.allocator, "Keys");
    defer std.testing.allocator.free(dir);
    var project = try Project.create(std.testing.allocator, dir, "empty", "Keys");
    defer project.deinit();

    try project.writeFile("scripts/old.lua",
        \\function on_update(self, dt)
        \\  if zigame.input.pressed("Space") then zigame.log("a key") end
        \\  if zigame.input.down("jump") then zigame.log("an action, fine") end
        \\  if zigame.input.released("Escape") then zigame.log("another key") end
        \\  local chosen = "W"
        \\  if zigame.input.down(chosen) then zigame.log("a variable, left alone") end
        \\  if zigame.input.action("fire") then zigame.log("the modern spelling") end
        \\end
        \\
    );
    const diagnostics = try validate.validateProject(std.testing.allocator, &project, &registry);
    defer validate.freeDiagnostics(std.testing.allocator, diagnostics);

    try std.testing.expect(hasWarning(diagnostics, "reads the key \"Space\" directly"));
    try std.testing.expect(hasWarning(diagnostics, "reads the key \"Escape\" directly"));
    // An ACTION is what the file is supposed to say, so it raises nothing; and
    // a name `check` cannot see (a variable) is left alone rather than guessed
    // about — a warning nobody can act on is worse than none.
    for (diagnostics) |diagnostic| {
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "\"jump\"") == null);
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "\"fire\"") == null);
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "chosen") == null);
    }
    // It names the line, so an editor can jump to it.
    var located = false;
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "\"Space\"") == null) continue;
        try std.testing.expectEqualStrings("scripts/old.lua", diagnostic.path.?);
        try std.testing.expectEqual(@as(?u32, 2), diagnostic.line);
        located = true;
    }
    try std.testing.expect(located);
}

test "the agent's guide explains the scene's sibling-order lists" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub(std.testing.allocator, "Ordered");
    defer std.testing.allocator.free(dir);
    var project = try Project.createWithOptions(std.testing.allocator, dir, "empty", "Ordered", .{ .git = false });
    defer project.deinit();
    const guide = try project.readFile(std.testing.allocator, "AGENTS.md", 1 << 20);
    defer std.testing.allocator.free(guide);
    // An agent reading a reordered scene meets both keys; it must know what
    // they are, that a load refuses a stale one, and which tool writes them.
    try std.testing.expect(std.mem.indexOf(u8, guide, "`\"children\": [") != null);
    try std.testing.expect(std.mem.indexOf(u8, guide, "`\"roots\": [") != null);
    try std.testing.expect(std.mem.indexOf(u8, guide, "`reparent` with an `index`") != null);
}

test "opening a project keeps the other servers a person put in .mcp.json" {
    // The file was replaced whole on every open: a person's own MCP servers for
    // the terminal `claude` vanished each time the editor started.
    // Only `mcpServers.zigame` is the engine's.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(std.testing.allocator, sandbox.path(), "empty", "Servers", .{ .git = false });
    defer project.deinit();
    try project.writeFile(".mcp.json",
        \\{ "mcpServers": { "other": { "command": "their-server", "args": ["--flag"] },
        \\  "zigame": { "type": "http", "url": "http://127.0.0.1:1/mcp" } }, "theirKey": 7 }
    );
    try project.writeAgentFiles(4242);
    const text = try project.readFile(std.testing.allocator, ".mcp.json", 1 << 16);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "their-server") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "theirKey") != null);
    try std.testing.expectEqual(@as(?u16, 4242), agent_files.parseMcpPort(std.testing.allocator, text));
    // A file that is not an object of servers is the engine's to write fresh.
    try project.writeFile(".mcp.json", "not json");
    try project.writeAgentFiles(4243);
    const fresh = try project.readFile(std.testing.allocator, ".mcp.json", 1 << 16);
    defer std.testing.allocator.free(fresh);
    try std.testing.expectEqual(@as(?u16, 4243), agent_files.parseMcpPort(std.testing.allocator, fresh));
}

test "a write never follows a symbolic link out of the project" {
    // `git clone` keeps symlinks: a project whose `.mcp.json` pointed at a file
    // outside it had that file overwritten when the editor opened it.
    // Where this machine cannot make a link, it skips.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = try sandbox.sub(std.testing.allocator, "proj");
    defer std.testing.allocator.free(root);
    var project = try Project.createWithOptions(std.testing.allocator, root, "empty", "Linked", .{ .git = false });
    defer project.deinit();
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "outside.txt", .data = "theirs" });
    const outside = try sandbox.sub(std.testing.allocator, "outside.txt");
    defer std.testing.allocator.free(outside);
    var root_dir = try std.Io.Dir.cwd().openDir(std.testing.io, root, .{});
    defer root_dir.close(std.testing.io);
    root_dir.deleteFile(std.testing.io, ".mcp.json") catch {};
    root_dir.symLink(std.testing.io, outside, ".mcp.json", .{}) catch return error.SkipZigTest;
    try std.testing.expectError(error.PathEscapesProject, project.writeFile(".mcp.json", "{}"));
    try std.testing.expectError(error.PathEscapesProject, project.writeAgentFiles(4141));
    const kept = try sandbox.tmp.dir.readFileAlloc(std.testing.io, "outside.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("theirs", kept);
}

test "parseMcpPort reads the port back from .mcp.json and refuses anything else" {
    const json = try agent_files.renderMcpJson(std.testing.allocator, 4242);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqual(@as(?u16, 4242), agent_files.parseMcpPort(std.testing.allocator, json));
    try std.testing.expectEqual(@as(?u16, null), agent_files.parseMcpPort(std.testing.allocator, "not json"));
    try std.testing.expectEqual(@as(?u16, null), agent_files.parseMcpPort(std.testing.allocator, "{\"mcpServers\":{}}"));
    try std.testing.expectEqual(@as(?u16, null), agent_files.parseMcpPort(std.testing.allocator, "{\"mcpServers\":{\"zigame\":{\"url\":\"http://example.com:4242/mcp\"}}}"));
    try std.testing.expectEqual(@as(?u16, null), agent_files.parseMcpPort(std.testing.allocator, "{\"mcpServers\":{\"zigame\":{\"url\":\"http://127.0.0.1:0/mcp\"}}}"));
}

test "an example's own project.json keys survive the copy, with the new project's name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(std.testing.allocator, &.{ buffer[0..length], "fight" });
    defer std.testing.allocator.free(root);
    var project = try Project.createWithOptions(std.testing.allocator, root, "afterimage", "My Fight", .{ .git = false });
    defer project.deinit();
    const text = try project.readFile(std.testing.allocator, manifest_mod.file_name, manifest_mod.max_bytes);
    defer std.testing.allocator.free(text);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("My Fight", parsed.value.object.get("name").?.string);
    try std.testing.expectEqualStrings(manifest_mod.engine_version, parsed.value.object.get("engine").?.string);
    // The example's input map came along: its attacks are actions the copy knows.
    const input = parsed.value.object.get("input").?.object;
    try std.testing.expect(input.get("light") != null);
    try std.testing.expect(input.get("p2_light") != null);
    // The emptiest one says one thing beyond the name: a game waits for a
    // controller that goes.
    const plain_root = try std.fs.path.join(std.testing.allocator, &.{ buffer[0..length], "plain" });
    defer std.testing.allocator.free(plain_root);
    var plain = try Project.createWithOptions(std.testing.allocator, plain_root, "empty", "Plain", .{ .git = false });
    defer plain.deinit();
    const plain_text = try plain.readFile(std.testing.allocator, manifest_mod.file_name, manifest_mod.max_bytes);
    defer std.testing.allocator.free(plain_text);
    const bare = try manifest_mod.encode(std.testing.allocator, .{ .name = "Plain" });
    defer std.testing.allocator.free(bare);
    const expected = try std.mem.concat(std.testing.allocator, u8, &.{ bare[0 .. bare.len - "\n}\n".len], ",\n  \"input\": {\n    \"lost_controller\": \"pause\"\n  }\n}\n" });
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, plain_text);
}

test "adversarial-b3: resolveForWrite refuses dangling symlinks outside the project and writes under .git" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(std.testing.allocator, &.{ buffer[0..length], "proj" });
    defer std.testing.allocator.free(root);
    var project = try Project.createWithOptions(std.testing.allocator, root, "empty", "WriteDoor", .{ .git = false });
    defer project.deinit();

    // .git writes are always refused so a hook/config cannot be dropped.
    try std.testing.expectError(error.PathEscapesProject, project.resolveForWrite(std.testing.allocator, ".git/hooks/pre-commit"));
    try std.testing.expectError(error.PathEscapesProject, project.resolveForWrite(std.testing.allocator, ".GIT/config"));

    // A dangling symlink inside the project pointing outside is also refused.
    if (@import("builtin").os.tag != .windows) {
        const outside = try std.fs.path.join(std.testing.allocator, &.{ buffer[0..length], "never_created.txt" });
        defer std.testing.allocator.free(outside);
        const link = try std.fs.path.join(std.testing.allocator, &.{ root, "escape.png" });
        defer std.testing.allocator.free(link);
        try std.Io.Dir.cwd().symLink(std.testing.io, outside, link, .{});
        try std.testing.expectError(error.PathEscapesProject, project.resolveForWrite(std.testing.allocator, "escape.png"));
    }
}

test "on a machine with no git identity a new project's first commit is made once, as the engine: four git, nothing refused" {
    if (!@import("test_project.zig").hasGit()) return error.SkipZigTest;
    const git_process = @import("../util/git_process.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const first_root = try std.fs.path.join(allocator, &.{ buffer[0..length], "first" });
    defer allocator.free(first_root);
    const second_root = try std.fs.path.join(allocator, &.{ buffer[0..length], "second" });
    defer allocator.free(second_root);

    var first = try Project.createWithOptions(allocator, first_root, "empty", "First", .{ .git = true });
    first.deinit();
    const author = try git_process.run(allocator, std.testing.io, first_root, &.{ "git", "log", "-1", "--format=%an <%ae>" });
    defer allocator.free(author.stdout);
    defer allocator.free(author.stderr);
    // A machine whose git has an identity commits as it: nothing to fall back from.
    if (!std.mem.eql(u8, std.mem.trim(u8, author.stdout, " \r\n"), "zigame <zigame@localhost>")) return error.SkipZigTest;

    // init, the line-ending setting, add, and one commit: no commit that git
    // refuses first ("Please tell me who you are") and makes again.
    const before = git_process.spawnCount();
    var second = try Project.createWithOptions(allocator, second_root, "empty", "Second", .{ .git = true });
    second.deinit();
    try std.testing.expectEqual(@as(usize, 4), git_process.spawnCount() - before);
    const count = try git_process.run(allocator, std.testing.io, second_root, &.{ "git", "rev-list", "--count", "HEAD" });
    defer allocator.free(count.stdout);
    defer allocator.free(count.stderr);
    try std.testing.expectEqualStrings("1", std.mem.trim(u8, count.stdout, " \r\n"));
}
