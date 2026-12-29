//! `zigame check` for the project files: the manifest, every scene against the
//! registry, and the assets they reference. Produces `api.Diagnostic`s with a
//! project-relative path (and a line for JSON syntax errors) so the agent can
//! go straight to the problem.
const std = @import("std");
const project_mod = @import("project.zig");
const manifest_mod = @import("manifest.zig");
const behaviour = @import("behaviour.zig");
const serialization = @import("../scene/serialization.zig");
const prefab = @import("../scene/prefab.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const field_access = @import("../ecs/field_access.zig");
const components = @import("../components/mod.zig");
const ops_api = @import("../ops/api.zig");
const blocking_io = @import("../util/blocking_io.zig");
const gltf = @import("../assets/gltf.zig");
const asset_path = @import("../assets/asset_path.zig");
const picture = @import("../image/picture.zig");
const material_file = @import("../assets/material_file.zig");
const mip_chain = @import("../assets/mip_chain.zig");
const import_settings = @import("../assets/import_settings.zig");
const asset_usage = @import("../assets/usage.zig");
const collision_layers = @import("../physics/layers.zig");
const save_format = @import("../save/save.zig");
const action_map = @import("../runtime/action_map.zig");
const action_check = @import("action_check.zig");
const action_context = @import("../runtime/action_context.zig");
const input_check = @import("input_check.zig");
const touch_layout = @import("touch_layout.zig");
const haptics = @import("../runtime/haptics.zig");
const quest_control = @import("../story/quest_control.zig");
const script_scenes = @import("script_scenes.zig");
const story_check = @import("story_check.zig");
const pad_light = @import("../runtime/pad_light.zig");
const rumble_patterns = @import("../runtime/rumble_patterns.zig");
const environment_check = @import("environment_check.zig");
const glow_check = @import("glow_check.zig");
const weather_check = @import("weather_check.zig");
const render_check = @import("render_check.zig");
const skin_check = @import("skin_check.zig");
const layer_check = @import("layer_check.zig");
const states_check = @import("states_check.zig");
const effects_check = @import("effects_check.zig");
const effects_mod = @import("../effects/effects.zig");
const cue_check = @import("cue_check.zig");
const net_check = @import("net_check.zig");
const cue_file = @import("../cues/cue_file.zig");
const limb_check = @import("limb_check.zig");
const nav_check = @import("nav_check.zig");
const ragdoll_check = @import("ragdoll_check.zig");
const pose_check = @import("pose_check.zig");
const shape_check = @import("shape_check.zig");
const cloth_check = @import("cloth_check.zig");
const procgen_check = @import("procgen_check.zig");
const fight_check = @import("fight_check.zig");
const agent_files = @import("agent_files.zig");
const packed_files = @import("packed_files.zig");
const scene_set = @import("../scene/scene_set.zig");
const prompts = @import("prompts.zig");
const button_prompt = @import("../ui/button_prompt.zig");
const templates = @import("templates.zig");
const Nearest = @import("../util/nearest_name.zig").Nearest;
const texture_check = @import("texture_check.zig");

pub const Project = project_mod.Project;
pub const Diagnostic = ops_api.Diagnostic;
pub const Severity = ops_api.Severity;
const World = world_mod.World;
const ComponentRegistry = registry_mod.ComponentRegistry;

/// Directory scenes live in.
pub const scenes_dir = "scenes";
pub const scripts_dir = "scripts";

/// Accumulates diagnostics; every string is owned by `allocator`.
const Collector = struct {
    allocator: std.mem.Allocator,
    creatures: ?*@import("creature_check.zig").Pending = null,
    list: std.ArrayList(Diagnostic) = .empty,
    /// The project's collision layers, read once from `project.json`, so a
    /// `Collider.layer` naming one that was never declared is caught here
    /// rather than by a body silently landing on `default`.
    layers: collision_layers.Matrix = .init(),
    /// Scenes some scene loads additively: they are levels under a
    /// persistent scene and use its camera. Borrowed from `checkScenes`.
    levels: []const []const u8 = &.{},
    /// And the scenes that load them.
    loaders: []const []const u8 = &.{},
    /// And what scripts load.
    script_scenes: ?*script_scenes.ScriptScenes = null,
    /// The files that were read for what is wrong inside them (`isFirstLook`).
    looked_into: std.BufSet,
    /// The start scene's `Variables`, copied: what a level loaded under it
    /// reads when it declares none of its own (D19 — the singletons are the
    /// base's), so a level's `add_to_variable coins` is judged against the
    /// game's `coins`.
    base_variables: ?components.Variables = null,
    /// The start scene's `Levels`, copied: what a `start_level` row names.
    base_levels: ?components.Levels = null,
    /// The time lines, conversations and quests, read once for every scene.
    stories: ?*story_check.Check = null,
    /// Who wears which picture, over every scene and prefab.
    textures: texture_check.Uses,
    /// What glows in the models and the material files.
    glowing: glow_check.Known,
    /// `input.contexts`: what an `InputContext` and an `enter_context` row name.
    contexts: action_context.Contexts = .{},
    /// `input` itself: what `{action:jump}` in a text names. Null when
    /// `project.json` does not read.
    map: ?action_map.ActionMap = null,
    /// The project's effects, read as something asks for one: for the settings
    /// a component or a row gives.
    effects: ?effects_mod.library.Library = null,
    /// What a networked game forgot, over all its scenes, prefabs and scripts.
    net: ?*net_check.Check = null,
    /// How long the looks into the project's archives may take. Null: as long as it takes.
    patience: ?packed_files.Patience = null,

    pub fn archivePatience(self: *Collector) ?*packed_files.Patience {
        return if (self.patience) |*patience| patience else null;
    }

    pub fn effectLibrary(self: *Collector, project: *const Project) *effects_mod.library.Library {
        if (self.effects == null) self.effects = .init(self.allocator, project.root);
        return &self.effects.?;
    }

    /// Whether `rel` is loaded under another scene somewhere.
    pub fn isLevel(self: *const Collector, rel: []const u8) bool {
        for (self.levels) |level| {
            if (scene_set.samePath(level, rel)) return true;
        }
        return false;
    }

    /// Whether nothing of another scene ever stands beside what `rel` has, as far as
    /// the project says it: no scene loads the other, and no script may.
    pub fn isAlone(self: *const Collector, rel: []const u8) error{OutOfMemory}!bool {
        for (self.loaders) |loader| {
            if (scene_set.samePath(loader, rel)) return false;
        }
        if (self.isLevel(rel)) return false;
        const scripts = self.script_scenes orelse return true;
        return !try scripts.mayJoin(rel);
    }

    pub fn add(self: *Collector, severity: Severity, path: ?[]const u8, line: ?u32, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        const message = try std.fmt.allocPrint(self.allocator, fmt, args);
        errdefer self.allocator.free(message);
        const owned_path: ?[]const u8 = if (path) |text| try self.allocator.dupe(u8, text) else null;
        errdefer if (owned_path) |text| self.allocator.free(text);
        try self.list.append(self.allocator, .{ .severity = severity, .message = message, .path = owned_path, .line = line });
    }

    /// Whether something was said of the file at `path` that has `words` in it.
    pub fn says(self: *const Collector, path: []const u8, words: []const u8) bool {
        for (self.list.items) |item| {
            if (std.mem.eql(u8, item.path orelse "", path) and std.mem.indexOf(u8, item.message, words) != null) return true;
        }
        return false;
    }

    /// Whether nobody has looked into the file at `path` yet; from now on
    /// somebody has. What is wrong inside it is told once, not again for each
    /// thing that uses the file.
    pub fn isFirstLook(self: *Collector, path: []const u8) error{OutOfMemory}!bool {
        if (self.looked_into.contains(path)) return false;
        try self.looked_into.insert(path);
        return true;
    }

    fn finish(self: *Collector) error{OutOfMemory}![]Diagnostic {
        return self.list.toOwnedSlice(self.allocator);
    }

    fn abandon(self: *Collector) void {
        freeDiagnostics(self.allocator, self.list.items);
        self.list.deinit(self.allocator);
    }
};

/// Free a slice returned by `validateProject`.
pub fn freeDiagnostics(allocator: std.mem.Allocator, diagnostics: []Diagnostic) void {
    for (diagnostics) |diagnostic| {
        allocator.free(diagnostic.message);
        if (diagnostic.path) |path| allocator.free(path);
    }
    allocator.free(diagnostics);
}

/// True when no diagnostic is an error.
pub fn isOk(diagnostics: []const Diagnostic) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity == .err) return false;
    }
    return true;
}

/// Validate the project: manifest sanity, every `scenes/*.json` parses and loads
/// against `registry`, referenced meshes are primitives or glTF files under
/// `assets/` that parse (and name an existing node), referenced textures are
/// PNGs that decode, referenced scripts exist. Caller frees with `freeDiagnostics`.
pub fn validateProject(allocator: std.mem.Allocator, project: *const Project, registry: *const ComponentRegistry) error{OutOfMemory}![]Diagnostic {
    return validateOpen(allocator, project, registry, &.{}, null);
}

/// The same with scenes open: what one of `open` plays, and the actions it waits for, are
/// asked of it as it is there, saved or not. `patience` is for the archives in the project.
pub fn validateOpen(allocator: std.mem.Allocator, project: *const Project, registry: *const ComponentRegistry, open: []const story_check.Open, patience: ?packed_files.Patience) error{OutOfMemory}![]Diagnostic {
    var collector = Collector{ .allocator = allocator, .looked_into = .init(allocator), .textures = .init(allocator), .patience = patience, .glowing = .init(allocator) };
    defer collector.looked_into.deinit();
    defer collector.textures.deinit();
    defer collector.glowing.deinit();
    errdefer collector.abandon();
    defer if (collector.map) |*map| map.deinit();
    defer if (collector.effects) |*known| known.deinit();

    collector.layers = readLayers(allocator, project);
    try checkManifest(&collector, project);
    try checkAgentGuide(allocator, &collector, project);
    try checkTagColors(&collector, project);
    try checkInputMap(allocator, &collector, project);
    try checkTouchLayout(allocator, &collector, project);
    try checkScriptInput(allocator, &collector, project);
    try checkImportSettings(allocator, &collector, project);
    try checkRecipes(allocator, &collector, project);
    // Where each asset came from and on what terms (docs/ASSETS.md -> "Credits and licences").
    try @import("../assets/credits.zig").checkProject(allocator, project, &collector);
    // The words of its sounds (docs/AUDIO.md -> "Subtitles").
    try @import("subtitle_check.zig").checkProject(allocator, project, &collector);
    // A compressed model put in by hand (docs/ASSETS.md -> "Compressed models").
    try @import("packed_check.zig").checkProject(allocator, project, &collector);
    // The bodies beside skinned models (docs/PHYSICS.md -> "A body from a skeleton").
    try @import("body_check.zig").checkProject(allocator, project, &collector);
    // Their poses (docs/RENDERING.md -> "Poses kept as a file").
    try pose_check.checkProject(allocator, project, &collector);
    // The clips they borrow (docs/RENDERING.md -> "Clips from another model").
    try @import("clip_check.zig").checkProject(allocator, project, &collector);
    // What stays out of a build for the keys that may be in it (docs/PACKAGING.md -> "What is copied, and what is not").
    try @import("private_files.zig").checkProject(allocator, project, &collector);
    // Keys in the project's history: the one that signs updates, and a `.env`.
    try @import("history_keys_check.zig").checkProject(allocator, project, &collector);
    // The game's own files against `perf.download_budget_mb`.
    try @import("download_check.zig").checkProject(allocator, project, &collector);
    try fight_check.movesets(allocator, &collector, project);
    // Time lines, conversations and quests: the files, then what each scene
    // plays, then the quests nobody starts (docs/STORY.md → "Checking").
    var stories = story_check.Check.init(allocator, project, registry);
    defer stories.deinit();
    stories.open = open;
    try stories.checkFiles(&collector);
    collector.stories = &stories;
    // Cues: what a moment looks and sounds like (docs/NETWORKING.md).
    {
        var effects = prefab.Library.init(allocator, registry, projectReader(project));
        defer effects.deinit();
        try cue_check.files(allocator, &collector, project, &effects);
    }
    var net = net_check.Check.init(allocator, project, registry);
    defer net.deinit();
    collector.net = &net;
    var loaded_by_scripts = script_scenes.ScriptScenes.init(allocator, project);
    defer loaded_by_scripts.deinit();
    collector.script_scenes = &loaded_by_scripts;
    var creature_arena = std.heap.ArenaAllocator.init(allocator);
    defer creature_arena.deinit();
    var creatures = try @import("creature_check.zig").Pending.scan(creature_arena.allocator(), project);
    collector.creatures = &creatures;
    try checkScenes(allocator, &collector, project, registry);
    collector.script_scenes = null;
    collector.stories = null;
    try stories.checkUnused(&collector);
    try checkPrefabs(allocator, &collector, project, registry);
    try creatures.finish(project, &collector);
    collector.creatures = null;
    try effects_check.checkFiles(allocator, &collector, project, null);
    try net.finish(&collector);
    collector.net = null;
    // What the pictures all of them wear cost (docs/ASSETS.md → "Pictures that cost more than they show").
    try collector.textures.report(project, &collector);
    try checkPrompts(allocator, &collector, project);
    try checkPackages(allocator, &collector, project);
    try @import("old_ways.zig").checkProject(allocator, &collector, project, registry);
    try @import("newer_file.zig").checkProject(allocator, &collector, project);

    return collector.finish();
}

/// What `validateProject` says of the files under `effects/`, or of `only` the
/// effect of that name: what `zigame effect <project> check` says, so the two
/// never differ. Caller frees with `freeDiagnostics`.
pub fn validateEffects(allocator: std.mem.Allocator, project: *const Project, only: ?[]const u8) error{OutOfMemory}![]Diagnostic {
    var collector = Collector{ .allocator = allocator, .looked_into = .init(allocator), .textures = .init(allocator), .glowing = .init(allocator) };
    defer collector.looked_into.deinit();
    defer collector.textures.deinit();
    defer collector.glowing.deinit();
    errdefer collector.abandon();
    try effects_check.checkFiles(allocator, &collector, project, only);
    return collector.finish();
}

/// **Every package against what `project.json` pins it to** (docs/PROJECT_FORMAT.md → "Packages"): a package whose files moved from the
/// recorded hash, whose folder is gone or whose `package.json` is wrong is an
/// ERROR — a publish refuses a project `check` refuses, so a tampered package
/// never ships — and a folder under `packages/` nothing pins is a warning.
fn checkPackages(allocator: std.mem.Allocator, collector: *Collector, project: *const Project) error{OutOfMemory}!void {
    const verify = @import("../packages/verify.zig");
    var report = try verify.inspect(allocator, blocking_io.io(), project.root, project.manifest().packages);
    defer report.deinit();
    for (report.skipped) |item| {
        try collector.add(.err, manifest_mod.file_name, null, "packages[{d}]{s}{s}: {s}", .{ item.index, if (item.name.len > 0) " " else "", item.name, item.why });
    }
    for (report.packages) |package| {
        if (package.state == .ok) continue;
        var path_buffer: [96]u8 = undefined;
        const path = switch (package.state) {
            .missing => manifest_mod.file_name,
            else => std.fmt.bufPrint(&path_buffer, "packages/{s}/package.json", .{package.name}) catch manifest_mod.file_name,
        };
        try collector.add(if (package.state.isError()) .err else .warn, path, null, "{s}", .{package.problem});
    }
}

/// **`prompts.json`**, the example prompts the empty chat offers
/// (`prompts.zig`). Read leniently — a file the chat cannot use only costs it
/// its chips — so every problem is a WARNING naming the entry. No file at all
/// is nothing to say: a project does not need suggestions.
fn checkPrompts(allocator: std.mem.Allocator, collector: *Collector, project: *const Project) error{OutOfMemory}!void {
    const bytes = project.readFile(allocator, prompts.file_name, prompts.max_file_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return,
        error.StreamTooLong => {
            try collector.add(.warn, prompts.file_name, null, "larger than {d} bytes; the chat shows no example prompts", .{prompts.max_file_bytes});
            return;
        },
        else => return,
    };
    defer allocator.free(bytes);
    var found: [8]prompts.Problem = undefined;
    const count = try prompts.diagnose(allocator, bytes, &found);
    for (found[0..count]) |problem| {
        var line: [256]u8 = undefined;
        try collector.add(.warn, prompts.file_name, null, "{s}", .{problem.describe(&line)});
    }
    // The template's three in a game that has become something else: the
    // chat hides them, and the agent is the one who knows the game.
    const held = try prompts.parse(allocator, bytes);
    if (try templates.outgrownPrompts(allocator, &held, project.defaultScenePath())) |template| {
        try collector.add(.warn, prompts.file_name, null, "still the {s} template's suggestions, but this game opens on {s}, not that template's scene, so the chat offers none: write three about this game", .{ template.name, project.defaultScenePath() });
    }
}

/// **The web page's touch controls** (`project.json` → `web.touch`,
/// docs/PROJECT_FORMAT.md → "Touch controls"): what the page would skip, each
/// a warning — the page plays without it (`touch_layout.zig` is lenient).
fn checkTouchLayout(allocator: std.mem.Allocator, collector: *Collector, project: *const Project) error{OutOfMemory}!void {
    const path = manifest_mod.file_name;
    const bytes = project.readFile(allocator, path, 1 << 20) catch return;
    defer allocator.free(bytes);
    var map = action_map.fromManifestJson(allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => return,
    };
    defer map.deinit();
    var problems: std.ArrayList([]u8) = .empty;
    defer {
        for (problems.items) |line| allocator.free(line);
        problems.deinit(allocator);
    }
    _ = try touch_layout.fromManifestJson(allocator, bytes, &map, &problems);
    for (problems.items) |line| try collector.add(.warn, path, null, "{s}", .{line});
}

/// **The input map** (`project.json` → `input`, docs/PROJECT_FORMAT.md). Every
/// binding is checked against the vocabulary the hosts actually report, so a
/// typo is caught at `check` time and not by a button that silently does
/// nothing.
/// What takes a seat on the join screen (`input.join_actions`) and one
/// keyboard split into hands (`input.keyboard_hands`, `runtime/join.zig`):
/// each hand owns keys, takes a seat with one of them, and no key is two
/// hands'.
fn checkJoinInput(collector: *Collector, path: []const u8, map: *const action_map.ActionMap) error{OutOfMemory}!void {
    if (map.hands_invalid) {
        try collector.add(.err, path, null, "input.keyboard_hands is up to {d} prefixes of 1 to {d} letters, each once: [\"p1_\", \"p2_\"], or {{\"prefix\": \"p1_\", \"name\": \"Left hand\"}} for its own label", .{ action_map.max_hands, action_map.max_prefix_len });
    }
    if (map.join_actions_invalid) {
        try collector.add(.err, path, null, "input.join_actions is 1 to {d} names of the actions that take a seat on the join screen", .{action_map.max_join_actions});
    }
    var buffer: [action_map.max_name_len * 2]u8 = undefined;
    for (0..map.join_action_count) |index| {
        const name = map.joinAction(index);
        var found = map.find(name) != null or action_map.builtin_map.find(name) != null;
        for (0..map.hand_count) |hand| {
            const prefixed = std.fmt.bufPrint(&buffer, "{s}{s}", .{ map.handPrefix(hand), name }) catch continue;
            if (map.find(prefixed) != null) found = true;
        }
        if (!found) try collector.add(.warn, path, null, "input.join_actions names \"{s}\", but no action is called that (nor a hand's, like p1_{s}), so it takes no seat", .{ name, name });
    }
    if (map.hand_count == 0) return;
    if (map.local_players < 2) {
        try collector.add(.warn, path, null, "input.keyboard_hands splits the keyboard, but only {d} plays at this machine (input.local_players): the hands take seats only on the join screen", .{map.local_players});
    } else if (!map.join_screen) {
        try collector.add(.warn, path, null, "input.keyboard_hands splits the keyboard on the join screen, and input.join_screen is false: the keyboard stays whole, player 1's", .{});
    }
    for (0..map.hand_count) |hand| {
        const prefix = map.handPrefix(hand);
        var owns = false;
        for (map.slice()) |*action| {
            if (map.handOf(action.getName()) != hand) continue;
            for (action.slice()) |*binding| {
                if (binding.source != .key or binding.name_len == 0) continue;
                owns = true;
                const owner = map.keyOwner(binding.getName()) orelse continue;
                if (owner != hand) try collector.add(.warn, path, null, "input \"{s}\": the key {s} is also {s}'s (\"{s}\"), and a key is one hand's, so it goes to that one", .{ action.getName(), binding.getName(), map.handName(owner), map.handPrefix(owner) });
            }
        }
        if (!owns) {
            try collector.add(.warn, path, null, "input.keyboard_hands \"{s}\": no action starting with it binds a key, so that hand has no keys", .{prefix});
        } else if (map.handJoinKey(hand) == null) {
            try collector.add(.warn, path, null, "input.keyboard_hands \"{s}\": none of its keys takes a seat; bind one to a join action (\"light\" in input.join_actions, which {s}light binds)", .{ prefix, prefix });
        }
    }
}

fn checkInputMap(allocator: std.mem.Allocator, collector: *Collector, project: *const Project) error{OutOfMemory}!void {
    const path = manifest_mod.file_name;
    const bytes = project.readFile(allocator, path, 1 << 20) catch return;
    defer allocator.free(bytes);
    collector.map = action_map.fromManifestJson(allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A manifest that is not JSON is `checkManifest`'s to report.
        error.Malformed => return,
    };
    const map = &collector.map.?;

    // The rumble switch is a flag; anything else leaves it on and is said.
    if (map.haptics_invalid) {
        try collector.add(.err, path, null, "input.haptics is the rumble switch: true or false", .{});
    }
    if (map.local_players_invalid) {
        try collector.add(.err, path, null, "input.local_players is how many people play at this machine: 1 to {d}", .{action_map.max_local_players});
    }
    // The join screen: a switch, and how many seats it waits for.
    if (map.join_screen_invalid) {
        try collector.add(.err, path, null, "input.join_screen is the join screen's switch: true or false", .{});
    }
    if (map.join_minimum_invalid) {
        try collector.add(.err, path, null, "input.join_minimum is how many seats the join screen waits for before Start plays: 1 to {d}", .{action_map.max_local_players});
    } else if (map.join_minimum > map.local_players) {
        try collector.add(.warn, path, null, "input.join_minimum is {d} but only {d} play at this machine (input.local_players): the join screen waits for all of them", .{ map.join_minimum, map.local_players });
    }
    try checkJoinInput(collector, path, map);
    if (map.pads.drop_in and map.local_players < 2 and !map.local_players_invalid) {
        try collector.add(.warn, path, null, "input.drop_in lets people join as the game runs, but it is a game for one (input.local_players): nobody can, unless a script makes it more with zigame.input.local_players(n)", .{});
    }
    collector.contexts = map.contexts;
    try input_check.actions(collector, path, map);
    try input_check.unreached(allocator, collector, path, project, &map.contexts);
    for (map.slice()) |*action| {
        const name = action.getName();
        if (name.len == 0) {
            try collector.add(.err, path, null, "\"input\" has an action with no name", .{});
            continue;
        }
        // An axis action lands in the snapshot under its own name, next to the
        // raw sticks — so an action called `leftx` would overwrite the stick it
        // is reading, and read itself for ever after.
        if (action_map.isKnownAxis(name)) {
            try collector.add(.err, path, null, "input \"{s}\": an action may not be named after a stick or trigger axis", .{name});
        }
        if (!std.math.isFinite(action.dead_zone) or action.dead_zone < 0 or action.dead_zone >= 1) {
            try collector.add(.err, path, null, "input \"{s}\": dead_zone is 0 to just under 1 (got {d})", .{ name, action.dead_zone });
        }
        if (!std.math.isFinite(action.scale) or action.scale == 0) {
            try collector.add(.err, path, null, "input \"{s}\": scale must be a number other than 0 (got {d})", .{ name, action.scale });
        }
        if (action.binding_count == 0 and action.trigger != .combo) {
            try collector.add(.warn, path, null, "input \"{s}\" has nothing bound to it, so nothing can ever press it", .{name});
        }
        for (action.slice()) |binding| {
            switch (binding.source) {
                .axis => if (!action_map.isKnownAxis(binding.main())) {
                    try collector.add(.err, path, null, "input \"{s}\": there is no axis called \"{s}\" (leftx, lefty, rightx, righty, lefttrigger, righttrigger, mousedx, mousedy, gyrox, gyroy)", .{ name, binding.main() });
                },
                .button => if (!action_map.isKnownButton(binding.main())) {
                    try collector.add(.err, path, null, "input \"{s}\": there is no gamepad button called \"{s}\" ({s})", .{ name, binding.main(), action_map.gamepad_button_list });
                },
                .mouse => if (!action_map.isKnownMouse(binding.main())) {
                    try collector.add(.err, path, null, "input \"{s}\": there is no mouse button called \"{s}\" (left, right, middle)", .{ name, binding.main() });
                },
                .key => if (binding.name_len == 0) {
                    try collector.add(.err, path, null, "input \"{s}\" is bound to an empty key name", .{name});
                },
            }
        }
        // Two actions of the same name never happen (the map is keyed), but an
        // axis action with only digital bindings is worth a word: it works, and
        // it means a gamepad stick will not drive it.
        if (action.kind == .axis) {
            var analogue = false;
            for (action.slice()) |binding| {
                if (binding.source == .axis) analogue = true;
            }
            if (!analogue) {
                try collector.add(.warn, path, null, "input \"{s}\" is an axis with no stick or trigger bound to it, so a gamepad cannot drive it", .{name});
            }
        }
    }
}

/// Whether `text`, a project.json that was read, says `key` itself.
fn hasKey(arena: std.mem.Allocator, text: []const u8, key: []const u8) error{OutOfMemory}!bool {
    const said = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{ .duplicate_field_behavior = .use_last }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => true,
    };
    return said != .object or said.object.contains(key);
}

fn checkManifest(collector: *Collector, project: *const Project) error{OutOfMemory}!void {
    const manifest = project.manifest();
    const path = manifest_mod.file_name;
    var arena: std.heap.ArenaAllocator = .init(collector.allocator);
    defer arena.deinit();
    if (manifest.name.len == 0) try collector.add(.err, path, null, "\"name\" is empty", .{});
    if (manifest.engine.len == 0) {
        try collector.add(.err, path, null, "\"engine\" is empty (expected \"{s}\")", .{manifest_mod.engine_version});
    } else if (!std.mem.eql(u8, manifest.engine, manifest_mod.engine_version)) {
        try collector.add(.warn, path, null, "project targets engine {s}; this engine is {s}", .{ manifest.engine, manifest_mod.engine_version });
    } else if (!try hasKey(arena.allocator(), project.manifest_text, "engine")) {
        try collector.add(.warn, path, null, "\"engine\" is missing, so the project counts as made with this zigame, {s}. If an older one made it, write that version, such as \"engine\": \"1.0.0\", and it goes on as it did there", .{manifest_mod.engine_version});
    }
    if (!std.mem.endsWith(u8, manifest.default_scene, ".json")) {
        try collector.add(.err, path, null, "\"default_scene\" must be a .json file (got \"{s}\")", .{manifest.default_scene});
    } else if (!std.mem.startsWith(u8, manifest.default_scene, scenes_dir ++ "/")) {
        try collector.add(.warn, path, null, "\"default_scene\" should live under {s}/ (got \"{s}\")", .{ scenes_dir, manifest.default_scene });
    }
    if (!project.exists(manifest.default_scene)) {
        try collector.add(.err, path, null, "\"default_scene\" {s} does not exist", .{manifest.default_scene});
    }
    // A style this engine does not draw (a newer engine's, a typo) is a
    // warning: the project opens and renders, new things just wear no style
    // (docs/RENDERING.md -> "Art styles").
    if (@import("art_styles.zig").manifestProblem(collector.allocator, project.manifest_text)) |problem| {
        try collector.add(.warn, path, null, "{s}", .{problem});
    }
    // What of its `behaviour` counts for nothing: the project opens without it.
    for (try behaviour.Said.in(manifest).problems(arena.allocator())) |problem| {
        try collector.add(.warn, path, std.math.lossyCast(u32, manifest_mod.keyPlace(project.manifest_text, behaviour.key).line), "{s}", .{problem});
    }
    if (manifest.icon) |icon_path| {
        if (icon_path.len > 0) {
            var image = @import("icon.zig").load(collector.allocator, project, icon_path) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try collector.add(.err, icon_path, null, "project icon: {s}", .{@import("icon.zig").describe(err)});
                return;
            };
            image.deinit(collector.allocator);
        }
    }
}

/// **The agent guide is older than this engine's descriptions** (docs/PROJECT_FORMAT.md → "The agent guide"). `AGENTS.md` and
/// `.claude/CLAUDE.md` carry a stamp — the engine version and the digest of
/// every description the guide was built from — and a guide whose stamp is not
/// this engine's teaches the agent tools, fields and recipes that may no longer
/// exist. ONE warning, on the first file that is out of date (naming the other
/// when it is too), with the fix in words. A missing file says nothing: a
/// project made by hand gets its guide the first time the editor or `zigame
/// mcp` opens it.
fn checkAgentGuide(allocator: std.mem.Allocator, collector: *Collector, project: *const Project) error{OutOfMemory}!void {
    var texts: [agent_files.guide_files.len]?[]u8 = @splat(null);
    defer for (texts) |maybe| if (maybe) |bytes| allocator.free(bytes);
    var any = false;
    for (agent_files.guide_files, &texts) |rel, *slot| {
        slot.* = project.readFile(allocator, rel, agent_files.max_guide_file_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (slot.* != null) any = true;
    }
    if (!any) return;

    const digest = try agent_files.descriptionsDigest(allocator);
    var first: ?usize = null;
    var second: ?usize = null;
    var inspections: [agent_files.guide_files.len]agent_files.Inspection = undefined;
    for (texts, &inspections, 0..) |maybe, *inspection, index| {
        inspection.* = agent_files.inspect(maybe, digest);
        switch (inspection.state) {
            .missing, .fresh => continue,
            .stale, .legacy, .no_block => {},
        }
        if (first == null) first = index else if (second == null) second = index;
    }
    const index = first orelse return;
    var message: std.Io.Writer.Allocating = .init(allocator);
    defer message.deinit();
    agent_files.writeStaleWarning(
        &message.writer,
        agent_files.guide_files[index],
        inspections[index],
        if (second) |other| agent_files.guide_files[other] else null,
        digest,
    ) catch return error.OutOfMemory;
    try collector.add(.warn, agent_files.guide_files[index], inspections[index].line, "{s}", .{message.written()});
}

/// **The scene tree's tag colours** (`editor.tag_colors`). The reader is
/// lenient — an entry it cannot use only costs its tag the saved colour, the
/// tree draws the automatic one — so each is a WARNING that says which entry,
/// what is wrong with it and what would be accepted.
fn checkTagColors(collector: *Collector, project: *const Project) error{OutOfMemory}!void {
    const tag_colors = @import("tag_colors.zig");
    const path = manifest_mod.file_name;
    var found: [16]tag_colors.Problem = undefined;
    const count = tag_colors.problems(project.manifest().editor, &found);
    for (found[0..count]) |problem| switch (problem.kind) {
        .not_an_object => try collector.add(.warn, path, null, "editor.tag_colors must be an object of tag -> colour (\"enemy\": \"red\"); the tree ignores it", .{}),
        .bad_tag => try collector.add(.warn, path, null, "editor.tag_colors: \"{s}\" is not a tag (1-31 bytes, no control characters); the entry is ignored", .{problem.tag}),
        .bad_color => try collector.add(.warn, path, null, "editor.tag_colors \"{s}\": \"{s}\" is not a colour ({s} or #rrggbb); the tree draws {s} in its automatic colour", .{ problem.tag, problem.value, tag_colors.palette_names, problem.tag }),
    };
}

/// **A script that reads a raw KEY.** `zigame.input.down("Space")` still
/// answers — an action is looked up first and a key second — but a key cannot
/// be rebound, a controller cannot press one, and the whole point of the input
/// map is that a game speaks its own vocabulary. One warning per call, with the
/// line, naming the key and what to do instead.
fn checkScriptInput(allocator: std.mem.Allocator, collector: *Collector, project: *const Project) error{OutOfMemory}!void {
    const io = blocking_io.io();
    const bytes = project.readFile(allocator, manifest_mod.file_name, 1 << 20) catch return;
    defer allocator.free(bytes);
    var map = action_map.fromManifestJson(allocator, bytes) catch return;
    defer map.deinit();

    const scripts_path = project.resolve(allocator, scripts_dir) catch return;
    defer allocator.free(scripts_path);
    var dir = std.Io.Dir.cwd().openDir(io, scripts_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".lua")) continue;
        const copy = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(copy);
        try names.append(allocator, copy);
    }
    std.mem.sort([]u8, names.items, {}, lessThanOwned);

    for (names.items) |file_name| {
        const rel = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ scripts_dir, file_name });
        defer allocator.free(rel);
        const source = project.readFile(allocator, rel, max_script_bytes) catch continue;
        defer allocator.free(source);
        try scanKeyReads(collector, &map, rel, source);
    }
}

/// Longest script `check` reads looking for raw key reads.
const max_script_bytes: usize = 1 << 20;

/// The three calls that take a key OR an action.
const key_read_calls = [_][]const u8{ "zigame.input.down(", "zigame.input.pressed(", "zigame.input.released(" };

fn scanKeyReads(collector: *Collector, map: *const action_map.ActionMap, rel: []const u8, source: []const u8) error{OutOfMemory}!void {
    var line: u32 = 1;
    var index: usize = 0;
    while (index < source.len) : (index += 1) {
        if (source[index] == '\n') {
            line += 1;
            continue;
        }
        for (key_read_calls) |call| {
            if (!std.mem.startsWith(u8, source[index..], call)) continue;
            const rest = source[index + call.len ..];
            const name = quotedArgument(rest) orelse break;
            if (map.find(name) == null) {
                try collector.add(.warn, rel, line, "reads the key \"{s}\" directly; bind an action in project.json \"input\" and use zigame.input.action(...) instead (docs/PROJECT_FORMAT.md -> \"Input map\")", .{name});
            }
            break;
        }
    }
}

/// The first argument of a call, when it is a plain string literal; null when
/// it is anything else (a variable, a concatenation), which `check` leaves
/// alone rather than guessing about.
fn quotedArgument(rest: []const u8) ?[]const u8 {
    if (rest.len == 0) return null;
    const quote = rest[0];
    if (quote != '"' and quote != '\'') return null;
    const end = std.mem.indexOfScalar(u8, rest[1..], quote) orelse return null;
    const name = rest[1 .. 1 + end];
    if (name.len == 0) return null;
    return name;
}

fn lessThanOwned(_: void, left: []u8, right: []u8) bool {
    return std.mem.lessThan(u8, left, right);
}

/// The collision layers `project.json` declares. A manifest that cannot be
/// read is the default matrix — `checkManifest` reports the file itself.
fn readLayers(allocator: std.mem.Allocator, project: *const Project) collision_layers.Matrix {
    const bytes = project.readFile(allocator, manifest_mod.file_name, 1 << 20) catch
        return collision_layers.Matrix.init();
    defer allocator.free(bytes);
    return collision_layers.fromManifest(allocator, bytes);
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn checkScenes(allocator: std.mem.Allocator, collector: *Collector, project: *const Project, registry: *const ComponentRegistry) error{OutOfMemory}!void {
    const io = blocking_io.io();
    const scenes_path = project.resolve(allocator, scenes_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A constant relative name never leaves the root.
        error.PathEscapesProject => unreachable,
    };
    defer allocator.free(scenes_path);

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var dir = std.Io.Dir.cwd().openDir(io, scenes_path, .{ .iterate = true }) catch |err| {
        try collector.add(if (err == error.FileNotFound) .warn else .err, scenes_dir, null, "cannot read {s}/ ({s})", .{ scenes_dir, @errorName(err) });
        return;
    };
    defer dir.close(io);
    var iter = dir.iterate();
    while (iter.next(io) catch |err| {
        try collector.add(.err, scenes_dir, null, "cannot list {s}/ ({s})", .{ scenes_dir, @errorName(err) });
        return;
    }) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        try names.append(allocator, try allocator.dupe(u8, entry.name));
    }
    std.mem.sort([]u8, names.items, {}, lessThan);
    if (names.items.len == 0) try collector.add(.warn, scenes_dir, null, "no scenes in {s}/", .{scenes_dir});

    // Which scenes are loaded UNDER another: a level under a
    // persistent scene uses that scene's camera, so it needs none of its own.
    var levels: std.ArrayList([]u8) = .empty;
    defer {
        for (levels.items) |level| allocator.free(level);
        levels.deinit(allocator);
    }
    var loaders: std.ArrayList([]u8) = .empty;
    defer {
        for (loaders.items) |loader| allocator.free(loader);
        loaders.deinit(allocator);
    }
    for (names.items) |name| {
        const rel = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ scenes_dir, name });
        const before = levels.items.len;
        errdefer allocator.free(rel);
        try collectLevels(allocator, project, registry, rel, &levels);
        if (levels.items.len > before) try loaders.append(allocator, rel) else allocator.free(rel);
    }
    collector.levels = levels.items;
    collector.loaders = loaders.items;
    if (collector.stories) |stories| stories.scenes = names.items.len;
    try readStartSingletons(allocator, collector, project, registry);

    for (names.items) |name| {
        const rel = try std.fs.path.join(allocator, &.{ scenes_dir, name });
        defer allocator.free(rel);
        std.mem.replaceScalar(u8, rel, '\\', '/');
        try checkScene(allocator, collector, project, registry, rel);
    }
    collector.levels = &.{};
    collector.loaders = &.{};
}

/// The start scene's `Variables` and `Levels`: the singletons every level under
/// it reads.
pub const StartLists = struct {
    variables: ?components.Variables = null,
    levels: ?components.Levels = null,

    fn of(world: *const World) StartLists {
        return .{
            .variables = if (components.variables_mod.tableConst(world)) |table| table.* else null,
            .levels = if (components.levels_mod.find(world)) |list| list.* else null,
        };
    }
};

/// They are read from the file, for the drawer, which has a level open and not
/// the start scene. Null when the start scene does not load.
pub fn readStartLists(allocator: std.mem.Allocator, project: *const Project, registry: *const ComponentRegistry) error{OutOfMemory}!?StartLists {
    var world = World.init(allocator);
    defer world.deinit();
    return if (try loadStartScene(allocator, project, registry, &world)) .of(&world) else null;
}

fn readStartSingletons(allocator: std.mem.Allocator, collector: *Collector, project: *const Project, registry: *const ComponentRegistry) error{OutOfMemory}!void {
    var world = World.init(allocator);
    defer world.deinit();
    if (!try loadStartScene(allocator, project, registry, &world)) return;
    const lists: StartLists = .of(&world);
    collector.base_variables = lists.variables;
    collector.base_levels = lists.levels;
    if (collector.net) |net| try net.start(&world);
}

/// The start scene into `world`, with its prefab instances expanded. False when
/// it does not load; `checkScene` reports the file.
fn loadStartScene(allocator: std.mem.Allocator, project: *const Project, registry: *const ComponentRegistry, world: *World) error{OutOfMemory}!bool {
    const bytes = project.readFile(allocator, project.manifest().default_scene, serialization.max_scene_bytes) catch return false;
    defer allocator.free(bytes);
    var library = prefab.Library.init(allocator, registry, projectReader(project));
    defer library.deinit();
    var diag = serialization.Diag{};
    prefab.loadText(&library, world, bytes, &diag, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return true;
}

/// Every scene `rel` loads additively: its `SubScenes` rows, its additive and
/// swap `SceneLoader`s, its `load_scene` rows with `additive` or `swap` —
/// read with its prefab instances expanded, so a door that lives in a prefab
/// counts wherever it is placed.
fn collectLevels(allocator: std.mem.Allocator, project: *const Project, registry: *const ComponentRegistry, rel: []const u8, levels: *std.ArrayList([]u8)) error{OutOfMemory}!void {
    const bytes = project.readFile(allocator, rel, serialization.max_scene_bytes) catch return;
    defer allocator.free(bytes);
    var world = World.init(allocator);
    defer world.deinit();
    var library = prefab.Library.init(allocator, registry, projectReader(project));
    defer library.deinit();
    var diag = serialization.Diag{};
    prefab.loadText(&library, &world, bytes, &diag, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // `checkScene` reports the file; it names no level.
        else => return,
    };
    if (components.sub_scenes_mod.find(&world)) |list| {
        for (list.rows()) |*row| try levels.append(allocator, try allocator.dupe(u8, row.getPath()));
    }
    // A `Levels` list's scenes are loaded under it by `start_level`.
    if (components.levels_mod.find(&world)) |list| {
        for (list.rows()) |*row| try levels.append(allocator, try allocator.dupe(u8, row.getScene()));
    }
    for (world.entitiesWith(components.SceneLoader)) |entity| {
        const loader = world.getComponent(entity, components.SceneLoader) orelse continue;
        if (loader.mode == .replace) continue;
        try levels.append(allocator, try allocator.dupe(u8, loader.getScene()));
    }
    for (registry.allMetas()) |*meta| {
        const table = meta.rowTable(components.reactions.table_name) orelse continue;
        if (table.stride != @sizeOf(components.Reaction)) continue;
        const store = world.getStore(meta.type_id) orelse continue;
        for (store.entities()) |entity| {
            const ptr = world.getComponentByMeta(entity, meta) orelse continue;
            for (0..field_access.rowCount(ptr, table)) |index| {
                var row: components.Reaction = .{};
                @memcpy(std.mem.asBytes(&row), field_access.rowPtr(ptr, table, index)[0..@sizeOf(components.Reaction)]);
                if (row.do != .load_scene) continue;
                const mode = components.reactions.parseSceneMode(row.getValue()) orelse continue;
                if (mode != .additive and mode != .swap) continue;
                try levels.append(allocator, try allocator.dupe(u8, row.getTarget()));
            }
        }
    }
}

fn checkScene(allocator: std.mem.Allocator, collector: *Collector, project: *const Project, registry: *const ComponentRegistry, rel: []const u8) error{OutOfMemory}!void {
    const bytes = project.readFile(allocator, rel, serialization.max_scene_bytes) catch |err| {
        try collector.add(.err, rel, null, "cannot read scene ({s})", .{@errorName(err)});
        return;
    };
    defer allocator.free(bytes);

    // Parse once with position tracking so syntax errors carry a line.
    var scanner = std.json.Scanner.initCompleteInput(allocator, bytes);
    defer scanner.deinit();
    var json_diag = std.json.Diagnostics{};
    scanner.enableDiagnostics(&json_diag);
    var parsed = std.json.parseFromTokenSource(std.json.Value, allocator, &scanner, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try collector.add(.err, rel, @intCast(@min(json_diag.getLine(), std.math.maxInt(u32))), "invalid JSON ({s}) at column {d}", .{ @errorName(err), json_diag.getColumn() });
            return;
        },
    };
    defer parsed.deinit();

    // Prefab instances expand exactly as a load does (docs/PROJECT_FORMAT.md
    // → "Prefabs"): a missing prefab, a cycle or a bad override is this
    // scene's error at the instance's own line, and what a load forgives (an
    // override of an entity the prefab no longer has) is a warning there.
    var world = World.init(allocator);
    defer world.deinit();
    var library = prefab.Library.init(allocator, registry, projectReader(project));
    defer library.deinit();
    var notes = prefab.Notes.init(allocator);
    defer notes.deinit();
    var load_diag = serialization.Diag{};
    prefab.loadDocument(&library, &world, parsed.value, &load_diag, &notes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PrefabNotFound, error.PrefabCycle, error.InvalidPrefab => {
            const line = if (load_diag.entity) |id| prefab.lineOfEntity(bytes, id) else null;
            try collector.add(.err, rel, line, "{s}", .{load_diag.message()});
            return;
        },
        else => {
            // A failure inside an instance (an override naming a field the
            // component does not have) is that instance's: say its line.
            const line = if (load_diag.entity) |id|
                (if (prefab.isInstanceEntry(parsed.value, id)) prefab.lineOfEntity(bytes, id) else null)
            else
                null;
            try collector.add(.err, rel, line, "{s}", .{load_diag.message()});
            return;
        },
    };
    for (notes.items()) |item| {
        const line = if (item.entity) |id| prefab.lineOfEntity(bytes, id) else null;
        try collector.add(.warn, rel, line, "{s}", .{item.message});
    }

    try checkReferences(allocator, collector, project, &world, rel);
    try checkBehaviours(collector, project, registry, &world, rel);
    try checkLevels(collector, project, &world, rel);
    try environment_check.check(allocator, collector, project, &world, rel);
    // Strips and bulbs that glow and light nothing (docs/RENDERING.md -> "What glows").
    try glow_check.check(collector, &collector.glowing, &world, rel);
    // Weather and the lamps that come on at dusk (docs/RENDERING.md).
    try weather_check.check(collector, &world, rel, if (project.manifest().physicsSettings()) |settings| settings.mode == .@"2d" else |_| false);
    // Lod and the other scene-feature render components (docs/RENDERING.md).
    try render_check.check(allocator, collector, project, &world, rel, .{ .mesh = checkMeshAsset, .texture = checkTextureAsset });
    // Animation layers: the clips, trees and bones they name (docs/RENDERING.md).
    try layer_check.check(allocator, collector, project, &world, rel);
    // Animation state machines: the file, its names, the clips and layers (docs/RENDERING.md).
    try states_check.check(allocator, collector, project, &world, rel);
    try effects_check.check(allocator, collector, project, &world, rel);
    // Limb IK: the bones its limbs, fingers, body and look name (docs/RENDERING.md).
    try limb_check.check(allocator, collector, project, &world, rel);
    // Navigation: agents, areas, links and the level's own rules (docs/NAVIGATION.md).
    try nav_check.check(collector, &world, rel);
    // Characters that fall: their skeleton, body and get-up clips (docs/PHYSICS.md).
    try ragdoll_check.check(allocator, collector, project, registry, &world, rel);
    // Bones turned by hand: that the model has them (docs/RENDERING.md).
    try pose_check.check(allocator, collector, project, &world, rel);
    // Shapes worn by hand: that the model has them (docs/RENDERING.md -> "Morph targets").
    try shape_check.check(allocator, collector, project, &world, rel);
    // Clothes over each other: a mesh too fine for their thickness (docs/CLOTH.md -> "Layers").
    try cloth_check.check(allocator, collector, project, &world, rel);
    // The procedural worlds: graph files, edit logs, a relief taller than its
    // planet (docs/PROCGEN.md).
    try procgen_check.check(allocator, collector, project, &world, rel);
    // Fighters and their stages (docs/FIGHTING.md).
    try fight_check.scene(collector, project, &world, rel);
    // The input actions its switches and films wait for, and what it plays on a time line,
    // says and asks for (docs/STORY.md): asked of a scene that is open as it is there.
    if (collector.stories) |stories| {
        const seen = stories.openAt(rel) orelse &world;
        try action_check.check(allocator, collector, project, seen, rel);
        try stories.checkScene(collector, seen, rel, collector.isLevel(rel));
    }
    // What the clients of a networked game would never hear of (docs/NETWORKING.md).
    if (collector.net) |net| try net.scene(collector, &world, rel, collector.isLevel(rel));
    try collector.textures.gather(project, registry, &world, rel);
}

/// Prefab files as the core reads them: straight from the project.
/// A prefab library's reader over `project`'s files (also the screen
/// checks', `ui_validate.zig`).
pub fn projectReader(project: *const Project) prefab.Reader {
    return .{ .ctx = @constCast(project), .read = readProjectFile };
}

fn readProjectFile(ctx: *anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]u8 {
    const project: *const Project = @ptrCast(@alignCast(ctx));
    return project.readFile(allocator, path, serialization.max_scene_bytes);
}

/// **Every `prefabs/*.json`** parses, loads (its nested prefabs too) and has
/// exactly one root — whether or not a scene uses it yet, so a prefab is
/// never found broken for the first time by the person dropping it in.
fn checkPrefabs(allocator: std.mem.Allocator, collector: *Collector, project: *const Project, registry: *const ComponentRegistry) error{OutOfMemory}!void {
    const io = blocking_io.io();
    const folder_path = project.resolve(allocator, prefab.folder) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathEscapesProject => unreachable,
    };
    defer allocator.free(folder_path);
    var dir = std.Io.Dir.cwd().openDir(io, folder_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        try names.append(allocator, try allocator.dupe(u8, entry.name));
    }
    std.mem.sort([]u8, names.items, {}, lessThan);

    var library = prefab.Library.init(allocator, registry, projectReader(project));
    defer library.deinit();
    for (names.items) |name| {
        const rel = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefab.folder, name });
        defer allocator.free(rel);
        const bytes = project.readFile(allocator, rel, serialization.max_scene_bytes) catch |err| {
            try collector.add(.err, rel, null, "cannot read prefab ({s})", .{@errorName(err)});
            continue;
        };
        defer allocator.free(bytes);
        var scanner = std.json.Scanner.initCompleteInput(allocator, bytes);
        defer scanner.deinit();
        var json_diag = std.json.Diagnostics{};
        scanner.enableDiagnostics(&json_diag);
        var parsed = std.json.parseFromTokenSource(std.json.Value, allocator, &scanner, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try collector.add(.err, rel, @intCast(@min(json_diag.getLine(), std.math.maxInt(u32))), "invalid JSON ({s}) at column {d}", .{ @errorName(err), json_diag.getColumn() });
                continue;
            },
        };
        parsed.deinit();
        var diag = serialization.Diag{};
        const base = library.base(rel, &diag) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const line = if (diag.entity) |id| prefab.lineOfEntity(bytes, id) else null;
            try collector.add(.err, rel, line, "{s}", .{diag.message()});
            continue;
        };
        // What a row there plays. The rest of what one names, a variable, a
        // thing, a level, is of the scene the prefab is put into, and is asked
        // of it there.
        var entities = base.world.entityIterator();
        while (entities.next()) |entity| {
            var label_buffer: [96]u8 = undefined;
            var all = RowsOf{ .world = &base.world, .registry = registry, .entity = entity };
            while (all.next()) |found| {
                if (found.row.do != .cue and found.row.do != .play_effect) continue;
                try checkReactionRow(collector, project, registry, &base.world, entity, rel, entityLabel(&base.world, entity, &label_buffer), found.component, found.index, &found.row, null, null);
            }
        }
        if (collector.net) |net| try net.prefabFile(collector, &base.world, rel);
        try collector.textures.gather(project, registry, &base.world, rel);
    }
}

/// Every reaction row of one entity. Generic over the registry: any component
/// with a `reactions` table, one added later too.
const RowsOf = struct {
    world: *const World,
    registry: *const ComponentRegistry,
    entity: world_mod.Entity,
    meta: usize = 0,
    index: usize = 0,

    const Found = struct { component: []const u8, index: usize, row: components.Reaction };

    fn next(self: *RowsOf) ?Found {
        const metas = self.registry.allMetas();
        while (self.meta < metas.len) : ({
            self.meta += 1;
            self.index = 0;
        }) {
            const meta = &metas[self.meta];
            const table = meta.rowTable(components.reactions.table_name) orelse continue;
            const held = self.world.getComponentByMeta(self.entity, meta) orelse continue;
            if (table.stride != @sizeOf(components.Reaction) or self.index >= field_access.rowCount(held, table)) continue;
            var found = Found{ .component = meta.name, .index = self.index, .row = .{} };
            @memcpy(std.mem.asBytes(&found.row), field_access.rowPtr(held, table, self.index)[0..@sizeOf(components.Reaction)]);
            self.index += 1;
            return found;
        }
        return null;
    }
};

fn entityLabel(world: *const World, entity: world_mod.Entity, buffer: []u8) []const u8 {
    if (world.getName(entity)) |name| {
        return std.fmt.bufPrint(buffer, "\"{s}\" (id {d})", .{ name, entity }) catch "entity";
    }
    return std.fmt.bufPrint(buffer, "entity {d}", .{entity}) catch "entity";
}

/// **The behaviours a person built without code** (docs/PROJECT_FORMAT.md ->
/// `Variables` and `Reactions`): one variable table per scene, every `{name}`
/// in a `Label` answered by a variable, and every reaction row pointing at
/// something that exists. Generic over the registry: any component carrying a
/// `reactions` row table is checked, including one added later.
fn checkBehaviours(collector: *Collector, project: *const Project, registry: *const ComponentRegistry, world: *const World, rel: []const u8) error{OutOfMemory}!void {
    var label_buffer: [96]u8 = undefined;

    // One table, or "which one is the score in?" has no answer.
    const tables = world.entitiesWith(components.Variables);
    if (tables.len > 1) {
        const owner = components.variables_mod.owner(world).?;
        try collector.add(.err, rel, null, "this scene has {d} Variables components; a game has one (the first, {s}, is the one everything reads)", .{ tables.len, entityLabel(world, owner, &label_buffer) });
    }
    // A level under the start scene reads the start scene's variables when it
    // declares none of its own: the singletons are the base's.
    const variables = components.variables_mod.tableConst(world) orelse
        (if (collector.isLevel(rel) and collector.base_variables != null) &collector.base_variables.? else null);
    const level_list = components.levels_mod.find(world) orelse
        (if (collector.base_levels != null) &collector.base_levels.? else null);

    var iter = world.entityIterator();
    while (iter.next()) |entity| {
        const label = entityLabel(world, entity, &label_buffer);
        // A layer the project never declared is a typo that would otherwise
        // land the body on `default` and be found only by playing the level.
        if (world.getComponent(entity, components.Collider)) |collider| {
            try checkLayerName(collector, rel, label, "Collider", collider.getLayer());
            // A `mesh`/`convex` collider builds from its entity's own model
            // when it names no file; with no model to take it is a 1 m box
            // under whatever is drawn (run 6's fox fell through its islands).
            if (collider.withOwnModel(world.getComponent(entity, components.MeshRenderer)).needsModel()) {
                try collector.add(.warn, rel, null, "{s}: Collider.shape is {s} with no mesh, and the entity draws no model to take (no MeshRenderer, or a primitive): it collides as the box its size describes; name a glTF in Collider.mesh, or use shape box", .{ label, @tagName(collider.shape) });
            }
        }
        if (world.getComponent(entity, components.CharacterBody)) |character| {
            try checkLayerName(collector, rel, label, "CharacterBody", character.getLayer());
        }
        if (world.getComponent(entity, components.InputContext)) |found| {
            try input_check.component(collector, rel, label, &collector.contexts, found);
        }
        // `Spinner` still works, but `Mover` in `rotate` mode is where it lives
        // now (docs/PROJECT_FORMAT.md). One warning per entity, naming the swap.
        if (world.getComponent(entity, components.Spinner) != null and
            world.getComponent(entity, components.Mover) == null)
        {
            try collector.add(.warn, rel, null, "{s}: Spinner is superseded by Mover (mode: rotate, the same axis and speed); it still works, and goes one release after the drawer can swap it for you", .{label});
        }
        if (world.getComponent(entity, components.Label)) |text| {
            var binding = BindingCheck{ .collector = collector, .rel = rel, .label = label, .variables = variables };
            components.variables_mod.forEachBinding(text.getTemplate(), &binding, BindingCheck.visit);
            if (binding.failure) |err| return err;
            if (collector.map) |*map| if (button_prompt.unanswered(map, text.getTemplate())) |wrong| {
                var hint: [96]u8 = undefined;
                try collector.add(.err, rel, null, "{s}: the label shows {{action:{s}}}, and project.json's input has no action called \"{s}\"{s}", .{ label, wrong.name, wrong.name, wrong.hint(&hint) });
            };
        }
        var all = RowsOf{ .world = world, .registry = registry, .entity = entity };
        while (all.next()) |found| try checkReactionRow(collector, project, registry, world, entity, rel, label, found.component, found.index, &found.row, variables, level_list);
    }
}

/// **A game's `Levels` list** (docs/PROJECT_FORMAT.md -> "Levels and
/// progression"): every row names a level by a unique name and a scene that is
/// there and is not this one; the score variable is declared; the four screens
/// are in this scene's `Screens` list. A list outside the start scene is never
/// read, which is said too.
fn checkLevels(collector: *Collector, project: *const Project, world: *const World, rel: []const u8) error{OutOfMemory}!void {
    const lists = world.entitiesWith(components.Levels);
    if (lists.len == 0) return;
    var label_buffer: [96]u8 = undefined;
    const owner = components.levels_mod.owner(world).?;
    const label = entityLabel(world, owner, &label_buffer);
    if (lists.len > 1) {
        try collector.add(.warn, rel, null, "this scene has {d} Levels components; a game has one (the first, {s}, is the one read)", .{ lists.len, label });
    }
    if (!scene_set.samePath(project.manifest().default_scene, rel)) {
        try collector.add(.warn, rel, null, "{s}: Levels is read from the start scene only ({s}); this list is never used", .{ label, project.manifest().default_scene });
    }
    const list = components.levels_mod.find(world).?;
    if (list.rows().len == 0) try collector.add(.warn, rel, null, "{s}: Levels lists no level", .{label});
    for (list.rows(), 0..) |*row, index| {
        const number = index + 1;
        const name = row.getName();
        const scene = row.getScene();
        if (name.len == 0) try collector.add(.err, rel, null, "{s}: Levels row {d} has no name (the level select shows it)", .{ label, number });
        for (list.rows()[0..index], 1..) |*earlier, earlier_number| {
            if (name.len != 0 and std.mem.eql(u8, earlier.getName(), name)) {
                try collector.add(.err, rel, null, "{s}: Levels rows {d} and {d} are both called \"{s}\"", .{ label, earlier_number, number, name });
            }
            if (scene.len != 0 and scene_set.samePath(earlier.getScene(), scene)) {
                try collector.add(.err, rel, null, "{s}: Levels rows {d} and {d} both load {s}", .{ label, earlier_number, number, scene });
            }
        }
        if (scene.len == 0) {
            try collector.add(.err, rel, null, "{s}: Levels row {d} ({s}) names no scene", .{ label, number, name });
        } else if (scene_set.samePath(scene, rel)) {
            try collector.add(.err, rel, null, "{s}: Levels row {d} ({s}) lists this scene itself; a level is a scene loaded under this one", .{ label, number, name });
        } else if (!project.exists(scene)) {
            try collector.add(.err, rel, null, "{s}: Levels row {d} ({s}) loads \"{s}\", which does not exist", .{ label, number, name, scene });
        }
    }
    const score = list.getScoreVariable();
    if (score.len != 0) {
        const declared = if (components.variables_mod.tableConst(world)) |table| table.get(score) != null else false;
        if (!declared) try collector.add(.err, rel, null, "{s}: Levels.score_variable is \"{s}\", which this scene declares no variable for", .{ label, score });
    }
    const screens = components.screens_mod.find(world);
    const named_screens = [_]struct { field: []const u8, name: []const u8 }{
        .{ .field = "menu_screen", .name = list.getMenuScreen() },
        .{ .field = "hud_screen", .name = list.getHudScreen() },
        .{ .field = "complete_screen", .name = list.getCompleteScreen() },
        .{ .field = "finished_screen", .name = list.getFinishedScreen() },
    };
    for (named_screens) |named| {
        if (named.name.len == 0) continue;
        const listed = if (screens) |table| table.find(named.name) != null else false;
        if (!listed) try collector.add(.warn, rel, null, "{s}: Levels.{s} is \"{s}\", which this scene's Screens list does not have, so nothing comes up there", .{ label, named.field, named.name });
    }
}

/// A `layer` on a `Collider` or a `CharacterBody`, against what the project
/// declared. Empty is always fine: it means `default`.
fn checkLayerName(
    collector: *Collector,
    rel: []const u8,
    label: []const u8,
    component: []const u8,
    name: []const u8,
) error{OutOfMemory}!void {
    if (name.len == 0) return;
    if (collector.layers.indexOf(name) != null) return;
    try collector.add(.err, rel, null, "{s}: {s}.layer is \"{s}\", which this project does not declare (add it to \"collision\": {{\"layers\": [...]}} in project.json)", .{ label, component, name });
}

/// One `{name}` in a Label, answered by a variable or not. A binding nothing
/// answers shows as `{name}` on screen, which is how a typo survives a
/// playtest -- so it is an error here, not a shrug.
const BindingCheck = struct {
    collector: *Collector,
    rel: []const u8,
    label: []const u8,
    variables: ?*const components.Variables,
    failure: ?error{OutOfMemory} = null,

    fn visit(self: *BindingCheck, name: []const u8) void {
        if (self.variables) |table| {
            if (table.get(name) != null) return;
        }
        // An action's button is judged with the line it is in.
        if (button_prompt.isPrompt(name)) return;
        self.collector.add(.err, self.rel, null, "{s}: the label shows {{{s}}}, but this scene has no variable called \"{s}\" (add it to a Variables component)", .{ self.label, name, name }) catch |err| {
            self.failure = err;
        };
    }
};

fn checkReactionRow(
    collector: *Collector,
    project: *const Project,
    registry: *const ComponentRegistry,
    world: *const World,
    entity: world_mod.Entity,
    rel: []const u8,
    label: []const u8,
    component: []const u8,
    index: usize,
    row: *const components.Reaction,
    variables: ?*const components.Variables,
    level_list: ?*const components.Levels,
) error{OutOfMemory}!void {
    var found: [max_row_problems]RowProblem = undefined;
    const count = diagnoseReactionRow(.{
        .project = project,
        .registry = registry,
        .world = world,
        .variables = variables,
        .levels = level_list,
        .contexts = &collector.contexts,
        .rumbles = if (collector.map) |*map| &map.pads.rumbles else null,
        .entity = entity,
        .effects = if (row.do == .play_effect) collector.effectLibrary(project) else null,
    }, row, &found);
    for (found[0..count]) |problem| {
        var buffer: [max_problem_bytes]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        problem.write(&writer) catch {};
        try collector.add(problem.severity, rel, null, "{s}: {s} reaction {d} {s}", .{
            label,
            component,
            index + 1,
            writer.buffered(),
        });
    }
}

// ─── One reaction row, judged once ─────────────────────────────────────────
//
// `zigame check` and the drawer's row editor (`editor/reactions_editor.zig`)
// ask the SAME function what is wrong with a row, so an inline diagnostic under
// a row in the property grid and a `check` error can never disagree about
// whether a target exists. `check` prefixes the sentence with the scene entity
// and the component; the drawer prefixes it with nothing, because the row it is
// under is the subject.

/// How many problems one row can report at once: a `Name/Component.field`
/// target can name an entity nothing is called AND a component nothing is
/// called, and a person fixing one wants to be told about the other.
pub const max_row_problems: usize = 2;

/// Room for the longest sentence `RowProblem.write` produces: a value of 127
/// bytes quoted inside a wording that lists the ready patterns, or a target of
/// 47 bytes quoted twice. A caller whose buffer is too small says nothing at all.
pub const max_problem_bytes: usize = 512;

/// **What is wrong with one reaction row.** A predicate — "loads \"x\", which
/// does not exist" — with no subject in front of it, so both callers can say
/// what they are talking about in their own words.
pub const RowProblem = struct {
    severity: Severity,
    kind: Kind,
    /// The action the row would perform, for the wordings that name it.
    action: components.reactions.Action = .destroy,
    /// The text the sentence quotes: a variable, a component, a path, a name.
    subject: []const u8 = "",
    /// The component a missing field was looked for on.
    owner: []const u8 = "",
    /// The rule a value broke, in the words the op and a script error use.
    reason: []const u8 = "",

    pub const Kind = enum {
        /// The action writes a variable and the row names none.
        no_variable,
        /// It names one this scene never declares.
        unknown_variable,
        /// A `set_field` target that is not `Component.field`.
        not_component_field,
        /// A component name nothing in the registry answers to.
        no_such_component,
        /// A field name that component does not have.
        no_such_field,
        /// `play_sound` with no clip.
        no_sound,
        /// A clip that is not in the project.
        missing_sound,
        /// `load_scene` with no scene.
        no_scene,
        /// A scene file that is not in the project.
        missing_scene,
        missing_timeline,
        missing_talk,
        no_quest,
        missing_quest,
        /// A `load_scene` value that is not one of the four modes.
        bad_scene_mode,
        /// `emit_event` with no event name.
        unnamed_event,
        /// `emit_event` with a longer name than an event keeps.
        long_event,
        /// A save slot that is a path rather than a name.
        bad_slot,
        /// An entity name nothing in this scene is called.
        unknown_entity,
        /// A `rumble` value that is no pattern and no numbers in range; `reason`
        /// says which rule (`runtime/haptics.zig`).
        bad_rumble,
        /// A `pad_light` value that is no colour and time.
        bad_light,
        /// A `start_level` target the game's `Levels` list has no level for.
        unknown_level,
        /// `enter_context` or `leave_context` with no context.
        no_context,
        /// A context `input.contexts` has not.
        unknown_context,
        /// A player that is not 1 to 16.
        bad_player,
        /// `cue` with no name.
        no_cue,
        /// A cue that is no file of the project.
        missing_cue,
        /// A `cue` value that is neither empty nor `other`.
        bad_cue_about,
        /// Something only a widget on a screen can do.
        only_on_screen,
        /// An `ask` with no question.
        asks_nothing,
        /// A `play_effect` target neither the project nor the ready set has.
        missing_effect,
        /// A `play_effect` value that is not `name=value` words.
        bad_effect_settings,
        /// A setting the effect's file does not have; `owner` is the effect and
        /// `reason` the nearest it has, or empty.
        unknown_effect_setting,
        /// A number for a colour or a colour for a number; `owner` is the
        /// effect and `reason` what it takes.
        other_effect_setting,
        /// `play_effect` without a name, on an entity without an `Effect`.
        no_own_effect,
        /// Settings of a `play_effect` without a name: the entity's `Effect`
        /// has its own, and nothing reads these.
        unread_effect_settings,
    };

    pub fn write(self: RowProblem, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.kind) {
            .no_variable => try writer.print("({s}) names no variable", .{@tagName(self.action)}),
            .unknown_variable => try writer.print("writes \"{s}\", which this scene declares no variable for", .{self.subject}),
            .not_component_field => try writer.print("sets \"{s}\", which is not Component.field", .{self.subject}),
            .no_such_component => try writer.print("names no component \"{s}\"", .{self.subject}),
            .no_such_field => try writer.print("{s} has no field \"{s}\"", .{ self.owner, self.subject }),
            .no_sound => try writer.writeAll("plays no sound"),
            .missing_sound => try writer.print("plays \"{s}\", which does not exist", .{self.subject}),
            .no_scene => try writer.writeAll("loads no scene"),
            .missing_scene => try writer.print("loads \"{s}\", which does not exist", .{self.subject}),
            .missing_timeline => try writer.print("names the time line \"{s}\": no entity with a Timeline is called that, and there is no timelines/{s}.timeline.json", .{ self.subject, self.subject }),
            .missing_talk => try writer.print("names the conversation \"{s}\": no entity with a Talk is called that, and there is no talks/{s}.talk.json", .{ self.subject, self.subject }),
            .no_quest => try writer.writeAll("names no quest: put one in the target (harbour is quests/harbour.quest.json)"),
            .missing_quest => try writer.print("names the quest \"{s}\": there is no quests/{s}.quest.json", .{ self.subject, self.subject }),
            .bad_scene_mode => try writer.print("loads with \"{s}\", which is not replace, additive, unload or swap (empty is replace)", .{self.subject}),
            .unnamed_event => try writer.writeAll("emits an event with no name"),
            .long_event => try writer.print("emits \"{s}\", and an event keeps {d} bytes of its name (\"{s}\"): a script that listens for all of it hears nothing", .{ self.subject, components.event_bus.max_name_len, components.event_bus.kept(self.subject) }),
            .bad_slot => try writer.print("names the save slot \"{s}\", which is not a slot name (letters, digits, . - and _)", .{self.subject}),
            .unknown_entity => try writer.print("names \"{s}\", and nothing in this scene is called that", .{self.subject}),
            .bad_rumble => try writer.print("rumbles with \"{s}\": {s}", .{ self.subject, self.reason }),
            .bad_light => try writer.print("lights the controller with \"{s}\": {s}", .{ self.subject, pad_light.what_it_is }),
            .unknown_level => try writer.print("starts \"{s}\", which the game's Levels list has no level for (a name, a number from 1, next, current, or empty to continue)", .{self.subject}),
            .no_context => try writer.print("({s}) names no context", .{@tagName(self.action)}),
            .unknown_context => try writer.print("({s}) names \"{s}\", which input.contexts in project.json does not have", .{ @tagName(self.action), self.subject }),
            .bad_player => try writer.print("({s}) is for player \"{s}\", and a player is 1 to {d}", .{ @tagName(self.action), self.subject, components.input_context_mod.max_players }),
            .no_cue => try writer.writeAll("plays no cue"),
            .missing_cue => switch (cue_file.kindOf(self.subject)) {
                .file => try writer.print("plays the cue \"{s}\", and there is no cues/{s}.cue.json", .{ self.subject, self.subject }),
                .sound, .prefab => try writer.print("plays \"{s}\", which does not exist", .{self.subject}),
            },
            .bad_cue_about => try writer.print("plays a cue about \"{s}\": empty is this entity, other whoever the event is about besides", .{self.subject}),
            .only_on_screen => try writer.writeAll("types into a text field, which only a row on a screen can"),
            .asks_nothing => try writer.writeAll("asks nothing: the question goes in its value (\"Destroy {item.name}?\")"),
            .missing_effect => try writer.print("plays the effect \"{s}\", and there is no effects/{s}.effect.json and no ready effect of that name", .{ self.subject, self.subject }),
            .bad_effect_settings => try writer.print("plays an effect with \"{s}\", which is not settings: write name=value with spaces between, as in size=2 color=#ff8800", .{self.subject}),
            .unknown_effect_setting => {
                try writer.print("gives \"{s}\", and the effect {s} has no such setting", .{ self.subject, self.owner });
                if (self.reason.len > 0) try writer.print("; did you mean \"{s}\"?", .{self.reason});
            },
            .other_effect_setting => try writer.print("gives \"{s}\" to the effect {s} as the other kind: it is {s}", .{ self.subject, self.owner, self.reason }),
            .no_own_effect => try writer.writeAll("plays the entity's own effect, and it has none: name one, or give the entity an Effect"),
            .unread_effect_settings => try writer.print("plays the entity's own effect, which has its settings in its Effect: \"{s}\" is not read", .{self.subject}),
        }
    }
};

/// Everything judging a row needs. `project` is optional so a caller with no
/// files on disk (a unit test, an unsaved scene) still gets every other rule.
pub const RowContext = struct {
    project: ?*const Project = null,
    registry: *const ComponentRegistry,
    world: *const World,
    variables: ?*const components.Variables = null,
    /// The scene declares none and may be a level, but the start scene, whose
    /// variables it plays with, cannot be read: no variable's name is judged.
    variables_elsewhere: bool = false,
    /// The game's level list (the start scene's), for a `start_level` row's
    /// target; null judges no level name.
    levels: ?*const components.Levels = null,
    /// The input map's contexts, for an `enter_context` row's target; null
    /// judges no context's name.
    contexts: ?*const action_context.Contexts = null,
    /// The project's rumble patterns, for a `rumble` row's value; null judges
    /// no pattern's name.
    rumbles: ?*const rumble_patterns.Table = null,
    /// Whose row it is, for one that plays the entity's own effect; null
    /// judges no such row.
    entity: ?world_mod.Entity = null,
    /// The project's effects, for the settings a `play_effect` row gives; null
    /// judges no setting's name.
    effects: ?*effects_mod.library.Library = null,
};

const no_pattern = "no pattern has this name: " ++ rumble_patterns.ready_names ++ ", or one of input.rumbles";

/// Judge one row. Returns how many of `out` were filled, most important first;
/// zero means the row is fine.
///
/// ⚠ **The switch is exhaustive on purpose.** A new `reactions.Action` is a
/// compile error here (and in `editor/reactions_editor.zig`'s `targetKind` /
/// `valueKind`) until somebody says what its target means and what a wrong one
/// looks like — which is cheaper than an `else` arm that silently accepts
/// anything and a drawer that offers the wrong picker for it.
///
/// ```zig
/// var found: [validate.max_row_problems]validate.RowProblem = undefined;
/// if (validate.diagnoseReactionRow(ctx, &row, &found) > 0) { … }
/// ```
pub fn diagnoseReactionRow(
    ctx: RowContext,
    row: *const components.Reaction,
    out: *[max_row_problems]RowProblem,
) usize {
    const target = row.getTarget();
    var count: usize = 0;
    switch (row.do) {
        .add_to_variable, .set_variable => {
            if (target.len == 0) {
                out[count] = .{ .severity = .err, .kind = .no_variable, .action = row.do };
                return count + 1;
            }
            const known = if (ctx.variables) |table| table.get(target) != null else ctx.variables_elsewhere;
            if (!known) {
                out[count] = .{ .severity = .err, .kind = .unknown_variable, .action = row.do, .subject = target };
                count += 1;
            }
        },
        .set_field => {
            var rest = target;
            if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
                if (namedEntityProblem(ctx.world, rest[0..slash])) |problem| {
                    out[count] = problem;
                    count += 1;
                }
                rest = rest[slash + 1 ..];
            }
            const dot = std.mem.lastIndexOfScalar(u8, rest, '.') orelse {
                out[count] = .{ .severity = .err, .kind = .not_component_field, .action = row.do, .subject = target };
                return count + 1;
            };
            const meta = ctx.registry.getMetaByName(rest[0..dot]) orelse {
                out[count] = .{ .severity = .err, .kind = .no_such_component, .action = row.do, .subject = rest[0..dot] };
                return count + 1;
            };
            if (meta.field(rest[dot + 1 ..]) == null) {
                out[count] = .{
                    .severity = .err,
                    .kind = .no_such_field,
                    .action = row.do,
                    .subject = rest[dot + 1 ..],
                    .owner = meta.name,
                };
                count += 1;
            }
        },
        .enable, .disable => {
            var rest = target;
            if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
                if (namedEntityProblem(ctx.world, rest[0..slash])) |problem| {
                    out[count] = problem;
                    count += 1;
                }
                rest = rest[slash + 1 ..];
            }
            if (ctx.registry.getMetaByName(rest) == null) {
                out[count] = .{ .severity = .err, .kind = .no_such_component, .action = row.do, .subject = rest };
                count += 1;
            }
        },
        .play_sound => {
            if (target.len == 0) {
                out[count] = .{ .severity = .err, .kind = .no_sound, .action = row.do };
                count += 1;
            } else if (ctx.project) |project| {
                if (!project.exists(target)) {
                    out[count] = .{ .severity = .err, .kind = .missing_sound, .action = row.do, .subject = target };
                    count += 1;
                }
            }
        },
        .load_scene => {
            if (components.reactions.parseSceneMode(row.getValue()) == null) {
                out[count] = .{ .severity = .err, .kind = .bad_scene_mode, .action = row.do, .subject = row.getValue() };
                count += 1;
            }
            if (target.len == 0) {
                out[count] = .{ .severity = .err, .kind = .no_scene, .action = row.do };
                count += 1;
            } else if (ctx.project) |project| {
                if (!project.exists(target)) {
                    out[count] = .{ .severity = .err, .kind = .missing_scene, .action = row.do, .subject = target };
                    count += 1;
                }
            }
        },
        .show_text, .destroy => {
            if (target.len != 0) {
                if (namedEntityProblem(ctx.world, target)) |problem| {
                    out[count] = problem;
                    count += 1;
                }
            }
        },
        .emit_event => {
            if (target.len == 0) {
                out[count] = .{ .severity = .warn, .kind = .unnamed_event, .action = row.do };
                count += 1;
            } else if (target.len > components.event_bus.max_name_len) {
                out[count] = .{ .severity = .warn, .kind = .long_event, .action = row.do, .subject = target };
                count += 1;
            }
        },
        // Screens are named in the scene's `Screens` list, and a screen file
        // is validated as a whole by `ui_validate.zig` — there is nothing
        // about ONE row that can be wrong here beyond an empty name, which
        // `hide_screen` and `toggle_screen` read as "the screen this row is
        // on" (docs/UI.md).
        // Screens are named in the scene's `Screens` list, and a screen file is
        // validated as a whole by `project/ui_validate.zig` (which knows the
        // strings table and the open world) - there is nothing about ONE row
        // that can be wrong here beyond an empty name, which `hide_screen` and
        // `toggle_screen` read as "the screen this row is on" (docs/UI.md).
        .show_screen, .hide_screen, .toggle_screen, .quit_game => {},
        // A rumble's value is a pattern or `low, high, seconds`, judged by the
        // rule the op and `zigame.input.rumble` use; a row that breaks it would
        // be skipped at run time with only a log line to say why.
        .rumble => {
            const value = row.getValue();
            const parsed = haptics.parseText(value) catch {
                out[count] = .{ .severity = .err, .kind = .bad_rumble, .action = row.do, .subject = value, .reason = haptics.not_a_value };
                return count + 1;
            };
            if (parsed.problem()) |problem| {
                out[count] = .{ .severity = .err, .kind = .bad_rumble, .action = row.do, .subject = value, .reason = problem.describe() };
                count += 1;
            } else if (parsed.pattern.len != 0) if (ctx.rumbles) |rumbles| if (rumbles.find(parsed.pattern.slice()) == null) {
                out[count] = .{ .severity = .err, .kind = .bad_rumble, .action = row.do, .subject = value, .reason = no_pattern };
                count += 1;
            };
        },
        .pad_light => if (pad_light.parseAsk(row.getValue()) == null) {
            out[count] = .{ .severity = .err, .kind = .bad_light, .action = row.do, .subject = row.getValue() };
            count += 1;
        },
        // A level is named in the start scene's `Levels` list; the words
        // (`next`, `current`, empty) depend on what is playing and are always
        // an answer. The other two act on the level being played.
        .start_level => {
            if (ctx.levels) |list| {
                if (!components.levels_mod.isTargetWord(target) and list.find(target) == null) {
                    out[count] = .{ .severity = .err, .kind = .unknown_level, .action = row.do, .subject = target };
                    count += 1;
                }
            }
        },
        .complete_level, .leave_level, .host_game, .join_game, .leave_game => {},
        // An entity with a `Timeline`, or a file of `timelines/`.
        .play_timeline, .stop_timeline, .skip_timeline => {
            if (story_check.isUnknown(ctx.world, ctx.project, .timeline, target)) {
                out[count] = .{ .severity = .err, .kind = .missing_timeline, .action = row.do, .subject = target };
                count += 1;
            }
        },
        // An entity with a `Talk`, or a file of `talks/`.
        .start_talk, .stop_talk => {
            if (story_check.isUnknown(ctx.world, ctx.project, .talk, target)) {
                out[count] = .{ .severity = .err, .kind = .missing_talk, .action = row.do, .subject = target };
                count += 1;
            }
        },
        .start_quest => {
            const name = quest_control.nameOf(target);
            if (name.len == 0) {
                out[count] = .{ .severity = .err, .kind = .no_quest, .action = row.do };
                count += 1;
            } else if (story_check.isUnknown(ctx.world, ctx.project, .quest, name)) {
                out[count] = .{ .severity = .err, .kind = .missing_quest, .action = row.do, .subject = name };
                count += 1;
            }
        },
        .enter_context, .leave_context => {
            if (target.len == 0) {
                out[count] = .{ .severity = .err, .kind = .no_context, .action = row.do };
                count += 1;
            } else if (ctx.contexts) |contexts| {
                if (contexts.find(target) == null) {
                    out[count] = .{ .severity = .err, .kind = .unknown_context, .action = row.do, .subject = target };
                    count += 1;
                }
            }
            const value = std.mem.trim(u8, row.getValue(), " ");
            const player = std.fmt.parseFloat(f32, if (value.len == 0) "1" else value) catch 0;
            if (!(player >= 1 and player <= components.input_context_mod.max_players)) {
                out[count] = .{ .severity = .err, .kind = .bad_player, .action = row.do, .subject = value };
                count += 1;
            }
        },
        .cue => {
            if (target.len == 0) {
                out[count] = .{ .severity = .err, .kind = .no_cue, .action = row.do };
                count += 1;
            } else if (ctx.project) |project| {
                if (!cue_check.exists(project, target)) {
                    out[count] = .{ .severity = .err, .kind = .missing_cue, .action = row.do, .subject = target };
                    count += 1;
                }
            }
            if (row.getValue().len > 0 and !std.mem.eql(u8, row.getValue(), "other")) {
                out[count] = .{ .severity = .warn, .kind = .bad_cue_about, .action = row.do, .subject = row.getValue() };
                count += 1;
            }
        },
        // Judged with the fields of its screen (`ui_validate_rules.zig`).
        .type_text, .type_key => {
            if (ctx.world.entitiesWith(components.Screen).len == 0) {
                out[count] = .{ .severity = .warn, .kind = .only_on_screen, .action = row.do };
                count += 1;
            }
        },
        // Who hears the answer is judged with the screen (`ui_validate_menus.zig`).
        .ask => {
            if (std.mem.trim(u8, row.getValue(), " \t").len == 0) {
                out[count] = .{ .severity = .warn, .kind = .asks_nothing, .action = row.do };
                count += 1;
            }
        },
        .play_effect => return diagnoseEffectRow(ctx, row, out),
        .save_game, .load_game => {
            // An empty slot is `quick`, which is a real answer; a slot that is
            // a path is not, and would be refused at run time with nothing on
            // screen to say why.
            if (target.len != 0 and !save_format.slotIsValid(target)) {
                out[count] = .{ .severity = .err, .kind = .bad_slot, .action = row.do, .subject = target };
                count += 1;
            }
        },
    }
    return count;
}

/// A `play_effect` row: its effect is there, and has the settings it is given.
/// Without a name it is the entity's own `Effect`, which may still be put on
/// while the game runs: a warning, as an effect that plays without one of its
/// settings is.
fn diagnoseEffectRow(ctx: RowContext, row: *const components.Reaction, out: *[max_row_problems]RowProblem) usize {
    const name = row.getTarget();
    const written = std.mem.trim(u8, row.getValue(), " \t\r\n");
    var count: usize = 0;
    if (name.len == 0) {
        if (ctx.entity) |entity| if (ctx.world.getComponent(entity, components.Effect) == null) {
            out[count] = .{ .severity = .warn, .kind = .no_own_effect, .action = row.do };
            count += 1;
        };
        if (written.len > 0) {
            out[count] = .{ .severity = .warn, .kind = .unread_effect_settings, .action = row.do, .subject = written };
            count += 1;
        }
        return count;
    }
    if (ctx.project) |project| if (!effects_check.exists(project, name)) {
        out[count] = .{ .severity = .err, .kind = .missing_effect, .action = row.do, .subject = name };
        count += 1;
    };
    // As many as `effect_ops.playReaction` takes.
    var named: [effects_mod.definition.max_settings + 4]effects_mod.settings.Named = undefined;
    var why: effects_mod.format.Diag = .{};
    const given = effects_mod.settings.parseText(written, &named, &why) catch {
        out[count] = .{ .severity = .err, .kind = .bad_effect_settings, .action = row.do, .subject = written };
        return count + 1;
    };
    // A file that does not read has said so for itself.
    const entry = (ctx.effects orelse return count).getQuietly(name) orelse return count;
    // Without what every effect has: its size, its speed and its dice.
    var start: effects_mod.Start = .{ .name = name };
    for (start.take(given)) |*one| {
        if (count == out.len) break;
        const index = effects_mod.settings.indexOf(entry.definition, one.name) orelse {
            var nearest = Nearest.init(one.name);
            for (entry.definition.settings) |*setting| nearest.consider(setting.name.slice());
            out[count] = .{ .severity = .warn, .kind = .unknown_effect_setting, .action = row.do, .subject = one.name, .owner = name, .reason = nearest.best orelse "" };
            count += 1;
            continue;
        };
        const is_color = entry.definition.settings[index].color != null;
        if (is_color == (one.value == .color)) continue;
        out[count] = .{ .severity = .warn, .kind = .other_effect_setting, .action = row.do, .subject = one.name, .owner = name, .reason = if (is_color) "a colour" else "a number" };
        count += 1;
    }
    return count;
}

/// An entity a row names. A warning, not an error: it may be spawned while the
/// game runs.
fn namedEntityProblem(world: *const World, name: []const u8) ?RowProblem {
    var iter = world.entityIterator();
    while (iter.next()) |entity| {
        const candidate = world.getName(entity) orelse continue;
        if (std.mem.eql(u8, candidate, name)) return null;
    }
    return .{ .severity = .warn, .kind = .unknown_entity, .subject = name };
}

fn checkReferences(allocator: std.mem.Allocator, collector: *Collector, project: *const Project, world: *const World, rel: []const u8) error{OutOfMemory}!void {
    var has_camera = false;
    var label_buffer: [96]u8 = undefined;
    var iter = world.entityIterator();
    while (iter.next()) |entity| {
        const label = entityLabel(world, entity, &label_buffer);
        if (world.hasComponent(entity, components.CameraComponent)) has_camera = true;

        if (world.getComponent(entity, components.MeshRenderer)) |renderer| {
            const mesh = renderer.getMesh();
            if (mesh.len == 0) {
                try collector.add(.warn, rel, null, "{s}: MeshRenderer has no mesh", .{label});
            } else if (!components.mesh_renderer_mod.isPrimitiveMesh(mesh)) {
                if (collector.creatures) |pending| if (world.getComponent(entity, components.Fur)) |fur| try pending.worn(project, collector, mesh, fur);
                try checkMeshAsset(allocator, collector, project, rel, label, mesh, renderer.getVariant());
            }
            const material = renderer.getMaterial();
            if (asset_path.isAssetRef(material)) try checkTextureAsset(allocator, collector, project, rel, label, material);
            if (!world.hasComponent(entity, components.Transform)) {
                try collector.add(.warn, rel, null, "{s}: MeshRenderer without a Transform will not render", .{label});
            }
        }
        if (world.getComponent(entity, components.AudioSource)) |source| {
            const clip = source.getClip();
            if (clip.len == 0) {
                try collector.add(.warn, rel, null, "{s}: AudioSource has no clip", .{label});
            } else if (asset_path.escapesProject(clip)) {
                try collector.add(.err, rel, null, "{s}: clip \"{s}\" leaves the project (..)", .{ label, clip });
            } else if (!project.exists(clip)) {
                try collector.add(.err, rel, null, "{s}: clip \"{s}\" does not exist", .{ label, clip });
            } else if (asset_path.kindOf(clip) == .unknown and !isAudioFile(clip)) {
                // Not fatal: miniaudio decides what it can decode, and a WAV
                // named `.snd` still plays. But it is nearly always a typo.
                try collector.add(.warn, rel, null, "{s}: clip \"{s}\" is not a .wav or .ogg file", .{ label, clip });
            }
            if (source.spatial and !world.hasComponent(entity, components.Transform)) {
                try collector.add(.warn, rel, null, "{s}: a spatial AudioSource without a Transform is heard from the origin", .{label});
            }
        }
        if (world.getComponent(entity, components.ScriptComponent)) |script| {
            const path = script.getPath();
            if (path.len == 0) {
                try collector.add(.warn, rel, null, "{s}: Script has no path", .{label});
            } else if (!project.exists(path)) {
                try collector.add(.err, rel, null, "{s}: script \"{s}\" does not exist", .{ label, path });
            }
        }
        // A door that opens nothing, or a file that is not there.
        if (world.getComponent(entity, components.SceneLoader)) |loader| {
            const scene = loader.getScene();
            if (scene.len == 0) {
                try collector.add(.warn, rel, null, "{s}: SceneLoader has no scene, so it opens nothing", .{label});
            } else if (!project.exists(scene)) {
                try collector.add(.err, rel, null, "{s}: SceneLoader opens \"{s}\", which does not exist", .{ label, scene });
            } else if (loader.mode == .swap and scene_set.samePath(scene, rel)) {
                try collector.add(.err, rel, null, "{s}: SceneLoader swaps this scene for itself", .{label});
            }
        }
        // A gun or a nest whose prefab file is not there makes nothing.
        if (world.getComponent(entity, components.Shooter)) |shooter| {
            if (shooter.prefab_path_len > 0 and !project.exists(shooter.getPrefabPath())) try collector.add(.err, rel, null, "{s}: Shooter fires \"{s}\", which does not exist", .{ label, shooter.getPrefabPath() });
        }
        if (world.getComponent(entity, components.Spawner)) |spawner| {
            if (spawner.prefab_path_len > 0 and !project.exists(spawner.getPrefabPath())) try collector.add(.warn, rel, null, "{s}: Spawner makes copies of \"{s}\", which does not exist", .{ label, spawner.getPrefabPath() });
        }
        if (world.getComponent(entity, components.SubScenes)) |list| {
            for (list.rows(), 0..) |*row, index| {
                const scene = row.getPath();
                if (scene.len == 0) {
                    try collector.add(.err, rel, null, "{s}: SubScenes row {d} names no scene", .{ label, index + 1 });
                } else if (scene_set.samePath(scene, rel)) {
                    try collector.add(.err, rel, null, "{s}: SubScenes row {d} lists this scene itself", .{ label, index + 1 });
                } else if (!project.exists(scene)) {
                    try collector.add(.err, rel, null, "{s}: SubScenes row {d} loads \"{s}\", which does not exist", .{ label, index + 1, scene });
                }
            }
        }
    }
    if (!has_camera and !collector.isLevel(rel)) try collector.add(.warn, rel, null, "scene has no Camera; the preview uses the editor camera only", .{});
}

/// Whether the path ends in a container the engine is built to decode. FLAC and
/// MP3 are deliberately compiled out (docs/AUDIO.md "Formats"), so naming one is
/// worth a warning even though the file exists.
fn isAudioFile(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".wav") or std.ascii.endsWithIgnoreCase(path, ".ogg");
}

/// The canonical `assets/...` path of a reference, or a diagnostic when it is
/// malformed, leaves the project or does not exist.
fn locateAsset(collector: *Collector, project: *const Project, rel: []const u8, label: []const u8, what: []const u8, name: []const u8, buffer: []u8) error{OutOfMemory}!?[]const u8 {
    const path = asset_path.normalize(buffer, name) orelse {
        try collector.add(.err, rel, null, "{s}: {s} \"{s}\" is not a valid asset path", .{ label, what, name });
        return null;
    };
    if (asset_path.escapesProject(path)) {
        try collector.add(.err, rel, null, "{s}: {s} \"{s}\" leaves the project (..)", .{ label, what, name });
        return null;
    }
    if (!project.exists(path)) {
        try collector.add(.err, rel, null, "{s}: {s} \"{s}\" is not a primitive (cube, sphere, plane, cylinder, cone, torus) and {s} does not exist", .{ label, what, name, path });
        return null;
    }
    return path;
}

/// A `MeshRenderer.mesh` that is not a primitive: a glTF/GLB under `assets/`
/// that must exist, parse, and (with `#Name`) contain that node. A `variant` it
/// does not offer draws the file's own look, and is said.
fn checkMeshAsset(allocator: std.mem.Allocator, collector: *Collector, project: *const Project, rel: []const u8, label: []const u8, name: []const u8, variant: []const u8) error{OutOfMemory}!void {
    const ref = asset_path.parseRef(name);
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const path = (try locateAsset(collector, project, rel, label, "mesh", ref.path, &buffer)) orelse return;
    switch (asset_path.kindOf(path)) {
        .gltf => {},
        .picture => return collector.add(.err, rel, null, "{s}: mesh \"{s}\" is a texture; meshes are primitives or .glb/.gltf files (put the picture in \"material\")", .{ label, name }),
        .material => return collector.add(.err, rel, null, "{s}: mesh \"{s}\" is a material file; meshes are primitives or .glb/.gltf files (put it in \"material\")", .{ label, name }),
        .shader => return collector.add(.err, rel, null, "{s}: mesh \"{s}\" is a shader; meshes are primitives or .glb/.gltf files (a shader goes in Material.shader)", .{ label, name }),
        .lut => return collector.add(.err, rel, null, "{s}: mesh \"{s}\" is a colour LUT; meshes are primitives or .glb/.gltf files (a LUT goes in PostProcess.lut)", .{ label, name }),
        .unknown => return collector.add(.err, rel, null, "{s}: mesh \"{s}\" is not a .glb/.gltf file", .{ label, name }),
    }
    const absolute = project.resolve(allocator, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathEscapesProject => return collector.add(.err, rel, null, "{s}: mesh \"{s}\" leaves the project", .{ label, name }),
    };
    defer allocator.free(absolute);
    var diag = gltf.Diag{};
    var model = gltf.loadFile(allocator, absolute, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
            return collector.add(.err, rel, null, "{s}: mesh \"{s}\": {s} ({s})", .{ label, name, detail, path });
        },
    };
    defer model.deinit();
    if (model.primitives.len == 0) {
        try collector.add(.warn, rel, null, "{s}: mesh \"{s}\" has no triangle primitives; nothing will draw", .{ label, name });
    }
    try collector.textures.keepModel(project, path, &model);
    try collector.glowing.keepModel(ref.path, &model);
    // A skin past what one draw can pose draws at rest (docs/RENDERING.md → "The joint cap").
    try skin_check.check(collector, rel, label, name, path, &model, ref.fragment);
    // Shapes that a project made with 1.0 does not reach (docs/RENDERING.md → "Morph targets").
    try shape_check.checkModel(collector, project, path, &model);
    if (variant.len > 0 and model.findVariant(variant) == null) {
        if (model.variants.len == 0) {
            try collector.add(.warn, rel, null, "{s}: mesh \"{s}\" has no variants, so \"{s}\" draws the file's own look", .{ label, name, variant });
        } else {
            const names = try std.mem.join(allocator, ", ", model.variants[0..@min(model.variants.len, 12)]);
            defer allocator.free(names);
            try collector.add(.warn, rel, null, "{s}: mesh \"{s}\" has no variant named \"{s}\" (it has {s}); it draws the file's own look", .{ label, name, variant, names });
        }
    }
    // The file as the renderer loads it: a sidecar `merge` makes it one mesh,
    // and a `#Node` then names nothing (docs/ASSETS.md → "Import settings").
    const merged = import_settings.read(allocator, project, path).merge;
    if (merged) model.applyImport(.{ .merge = true }) catch {};
    if (ref.fragment) |fragment| {
        if (!model.hasPrimitiveNamed(fragment)) {
            const why: []const u8 = if (merged) " (its import settings merge it into one mesh: drop the #node, or set merge to false)" else "";
            try collector.add(.err, rel, null, "{s}: mesh \"{s}\": {s} has no node named \"{s}\"{s}", .{ label, name, path, fragment, why });
        }
    }
}

/// A `MeshRenderer.material` naming a file: a picture under `assets/` that decodes,
/// or a material file that parses (docs/ASSETS.md -> "Materials as files").
fn checkTextureAsset(allocator: std.mem.Allocator, collector: *Collector, project: *const Project, rel: []const u8, label: []const u8, name: []const u8) error{OutOfMemory}!void {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const path = (try locateAsset(collector, project, rel, label, "material", name, &buffer)) orelse return;
    if (asset_path.kindOf(path) == .material) return checkMaterialFile(allocator, collector, project, rel, label, name, path);
    if (asset_path.kindOf(path) != .picture) {
        return collector.add(.err, rel, null, "{s}: material \"{s}\" must be a preset, #rrggbb, a picture (" ++ picture.extensions_text ++ ") or a material .json under assets/", .{ label, name });
    }
    const bytes = project.readFile(allocator, path, gltf.max_file_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return collector.add(.err, rel, null, "{s}: material \"{s}\": cannot read {s} ({s})", .{ label, name, path, @errorName(err) }),
    };
    defer allocator.free(bytes);
    var image = picture.decode(allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return collector.add(.err, rel, null, "{s}: material \"{s}\": {s} is {s}", .{ label, name, path, picture.explain(bytes, err) }),
    };
    defer image.deinit(allocator);
    if (mip_chain.TooBig.of(image.width, image.height)) |big| {
        try collector.add(.warn, rel, null, "{s}: material \"{s}\": {s}: {f}", .{ label, name, path, big });
    }
}

/// A material file names the same fields the `Material` component does, so a
/// mistake in one is the same diagnostic as a mistake in the other.
fn checkMaterialFile(
    allocator: std.mem.Allocator,
    collector: *Collector,
    project: *const Project,
    rel: []const u8,
    label: []const u8,
    name: []const u8,
    path: []const u8,
) error{OutOfMemory}!void {
    if (!try collector.isFirstLook(path)) return;
    const bytes = project.readFile(allocator, path, material_file.max_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return collector.add(.err, rel, null, "{s}: material \"{s}\": cannot read {s} ({s})", .{ label, name, path, @errorName(err) }),
    };
    defer allocator.free(bytes);
    var diag = material_file.Diag{};
    const material = material_file.parse(allocator, bytes, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return collector.add(.err, path, null, "not a valid material: {s}", .{diag.message()}),
    };
    try collector.glowing.keepMaterial(name, &material);
    // Its ramp and its custom shader, checked as an inline Material's are.
    try render_check.checkMaterial(allocator, collector, project, path, label, &material);
}

/// The largest made file `checkRecipes` reads to compare (a 120 s stereo
/// track is 21 MB).
const max_made_bytes: usize = 64 * 1024 * 1024;

/// Every `assets/**/<file>.recipe.json` (docs/AUDIO.md → "Making sounds and
/// music"): it must parse (an error naming the key); the file it made should
/// be there; that file should still be what it made (a hand edit or a
/// replacement would be thrown away by making it again); and a recipe from
/// another generator version is said to make a different sound now.
fn checkRecipes(allocator: std.mem.Allocator, collector: *Collector, project: *const Project) error{OutOfMemory}!void {
    const recipe = @import("../sound_design/recipe.zig");
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    try asset_usage.listFiles(allocator, project, asset_path.assets_dir, recipe.suffix, &names);
    for (names.items) |path| {
        const bytes = project.readFile(allocator, path, recipe.max_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try collector.add(.err, path, null, "cannot read ({s})", .{@errorName(err)});
                continue;
            },
        };
        defer allocator.free(bytes);
        var diag = recipe.Diag{};
        const document = recipe.parse(allocator, bytes, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try collector.add(.err, path, null, "{s}", .{diag.message()});
                continue;
            },
        };
        const asset = recipe.assetOf(path) orelse continue;
        const tool = switch (document.recipe) {
            .sound => "make_sound",
            .music => "make_music",
        };
        const contents = project.readFile(allocator, asset, max_made_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try collector.add(.warn, path, null, "there is no {s} for this recipe: make it again ({s} with from {s}) or delete the recipe", .{ asset, tool, asset });
                continue;
            },
        };
        defer allocator.free(contents);
        if (document.version != recipe.version) {
            try collector.add(.warn, path, null, "made by generator version {d}; this engine makes version {d}, so making it again would change {s}", .{ document.version, recipe.version, asset });
        }
        if (document.made) |made| {
            if (!made.matches(contents)) {
                try collector.add(.warn, path, null, "{s} is no longer the file this recipe made (edited or replaced since): {s} with from would replace it", .{ asset, tool });
            }
        }
    }
}

/// Every `assets/**/<file>.import.json`: it must parse, and the asset it
/// describes should exist — a sidecar for a file that is gone is settings
/// nobody will ever apply, and usually the leftovers of a delete done by hand.
fn checkImportSettings(allocator: std.mem.Allocator, collector: *Collector, project: *const Project) error{OutOfMemory}!void {
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    try asset_usage.listFiles(allocator, project, asset_path.assets_dir, import_settings.suffix, &names);
    for (names.items) |path| {
        const bytes = project.readFile(allocator, path, import_settings.max_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try collector.add(.err, path, null, "cannot read ({s})", .{@errorName(err)});
                continue;
            },
        };
        defer allocator.free(bytes);
        var diag = import_settings.Diag{};
        _ = import_settings.parse(allocator, bytes, &diag) catch {
            try collector.add(.err, path, null, "{s}", .{diag.message()});
            continue;
        };
        const asset = import_settings.assetOfSidecar(path) orelse continue;
        if (!project.exists(asset)) {
            try collector.add(.warn, path, null, "there is no {s} for these settings to apply to", .{asset});
        }
    }
}
