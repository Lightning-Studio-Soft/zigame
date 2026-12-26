//! In-memory `api.Ops` for exercising MCP clients without a project or a GPU
//! (`zig build mcp-stub`, and the mcp tests): a few seeded entities, a fake
//! component schema, scene save/load as JSON files, a screenshot that writes a
//! tiny valid PNG, and a log that records every call.
//!
//! Thread-safe: the MCP server calls ops from its listener thread, so every
//! entry point takes the mutex. (The engine's real implementation is reached
//! through the mailbox proxy instead — see the threading note in `ops/api.zig`.)
const std = @import("std");
const api = @import("../ops/api.zig");
const Entity = api.Entity;
const Stringify = std.json.Stringify;
const audio_buses = @import("../audio/buses.zig");
const action_map = @import("../runtime/action_map.zig");
const haptics = @import("../runtime/haptics.zig");
const letters = @import("../ui/letters.zig");
const ui_theme = @import("../ui/theme.zig");
const ui_strings = @import("../ui/strings.zig");
const environment_ops = @import("../ops/environment_ops.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;

/// A fake component: its field names, defaults and JSON Schema properties.
pub const ComponentSpec = struct {
    name: []const u8,
    fields: []const []const u8,
    defaults_json: []const u8,
    properties_json: []const u8,

    fn hasField(self: ComponentSpec, field: []const u8) bool {
        for (self.fields) |known| {
            if (std.mem.eql(u8, known, field)) return true;
        }
        return false;
    }
};

const vec3_schema = "{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"minItems\":3,\"maxItems\":3}";
const vec4_schema = "{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"minItems\":4,\"maxItems\":4}";

/// The components the stub pretends are registered.
pub const component_specs = [_]ComponentSpec{
    .{
        .name = "Transform",
        .fields = &.{ "position", "rotation", "scale" },
        .defaults_json = "{\"position\":[0,0,0],\"rotation\":[0,0,0,1],\"scale\":[1,1,1]}",
        .properties_json = "{\"position\":" ++ vec3_schema ++ ",\"rotation\":" ++ vec4_schema ++ ",\"scale\":" ++ vec3_schema ++ "}",
    },
    .{
        .name = "Camera",
        .fields = &.{ "fov", "near", "far" },
        .defaults_json = "{\"fov\":60,\"near\":0.1,\"far\":1000}",
        .properties_json = "{\"fov\":{\"type\":\"number\"},\"near\":{\"type\":\"number\"},\"far\":{\"type\":\"number\"}}",
    },
    .{
        .name = "Light",
        .fields = &.{ "color", "intensity" },
        .defaults_json = "{\"color\":[1,1,1,1],\"intensity\":1}",
        .properties_json = "{\"color\":" ++ vec4_schema ++ ",\"intensity\":{\"type\":\"number\"}}",
    },
    .{
        .name = "MeshRenderer",
        .fields = &.{ "mesh", "material" },
        .defaults_json = "{\"mesh\":\"cube\",\"material\":\"default\"}",
        .properties_json = "{\"mesh\":{\"type\":\"string\"},\"material\":{\"type\":\"string\"}}",
    },
    .{
        .name = "Spinner",
        .fields = &.{ "axis", "degrees_per_second" },
        .defaults_json = "{\"axis\":[0,1,0],\"degrees_per_second\":90}",
        .properties_json = "{\"axis\":" ++ vec3_schema ++ ",\"degrees_per_second\":{\"type\":\"number\"}}",
    },
};

fn findSpec(name: []const u8) ?ComponentSpec {
    for (component_specs) |spec| {
        if (std.mem.eql(u8, spec.name, name)) return spec;
    }
    return null;
}

/// The mix groups `play_sound` accepts, mirroring the engine's `Bus` enum.
pub const bus_names = [_][]const u8{ "sfx", "music", "ui", "voice" };

/// Width of the PNG `screenshot` writes (the requested size is logged, not honoured).
pub const png_width = 16;
/// Height of the PNG `screenshot` writes.
pub const png_height = 9;

pub const StubOps = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    entities: std.AutoArrayHashMapUnmanaged(Entity, Record) = .empty,
    next_entity: Entity = 1,
    play_state: api.PlayState = .stopped,
    log_lines: std.ArrayList(LogLine) = .empty,
    /// Mutations since the last `checkpoint` (its `files_changed`).
    mutations: u32 = 0,
    checkpoints: u32 = 0,
    /// The event trace the harness tools read (docs/TESTING.md).
    events: std.ArrayList(StubEvent) = .empty,
    /// Frames stepped, stamped onto new events.
    frame: u64 = 0,
    /// `set_time_controls`, echoed back by `get_state`.
    time_scale: f32 = 1,
    pause_on_error: bool = false,
    /// Injections accepted (a client-interop assertion).
    injections: u32 = 0,
    /// What `select` set, and what `get_selection` and `zigame://selection` read.
    selection: std.ArrayList(Entity) = .empty,
    selection_primary: ?Entity = null,
    /// What `set_debug_draw` turned on and `get_debug_draw` reads.
    debug_draw: api.DebugDraw = .{},
    debug_view: api.DebugView = .none,
    /// The game variables a client can drive without a project (fixed, so the
    /// stub still allocates nothing per call).
    variables: [8]StubVariable = @splat(.{}),
    variable_count: usize = 0,
    /// The one save slot the stub pretends to have written.
    save_slot: [48]u8 = @splat(0),
    save_slot_len: u8 = 0,
    /// The stub has a mixer too, so `set_bus_volume` and `get_buses` behave the
    /// way a caller expects without an audio device anywhere near it.
    buses: audio_buses.Table = .init(),
    /// Which of `stub_screens` are up (docs/UI.md): the stub has a title and a
    /// pause menu, so `show_screen` / `hide_screen` / `get_screens` are a real
    /// round trip rather than a constant.
    shown_screens: [2]bool = .{ true, false },
    /// The stub's theme and strings table, so `set_theme` and `set_string` can
    /// be read back the way a project's are.
    theme: ui_theme.Theme = .{},
    window_settings: @import("../project/manifest.zig").Window = .{},
    window_title: [256]u8 = @splat(0),
    settings_document: ?[]u8 = null,
    strings: ui_strings.Table = undefined,
    /// Instances `instantiate` has made of the stub's one prefab.
    prefab_instances: u32 = 0,
    /// The art style `set_art_style` last chose (null: none).
    art_style: ?@import("../project/art_styles.zig").Style = null,
    /// A real (small) world and registry for `get_environment` /
    /// `set_environment`, made on first use, so the MCP tests run the engine's
    /// own validation and presets rather than a copy of them.
    environment_scene: ?*EnvironmentScene = null,
    /// The stub's scene files: a start scene that is loaded and a level
    /// that is not, so `list_scenes`, an additive `load_scene`, `unload`, a
    /// rename and the start/active switches are a real round trip.
    scenes: [stub_scene_capacity]StubScene = stub_scene_seed,
    scene_count: usize = 2,

    const EnvironmentScene = struct {
        world: World,
        registry: ComponentRegistry,
    };

    const stub_scene_capacity = 8;

    /// One scene file the stub pretends is on disk.
    const StubScene = struct {
        path_buffer: [64]u8 = @splat(0),
        path_len: u8 = 0,
        loaded: bool = false,
        base: bool = false,
        active: bool = false,
        start: bool = false,

        fn init(text: []const u8, loaded: bool) StubScene {
            var scene = StubScene{ .loaded = loaded, .base = loaded, .active = loaded, .start = loaded };
            scene.setPath(text);
            return scene;
        }

        fn path(self: *const StubScene) []const u8 {
            return self.path_buffer[0..self.path_len];
        }

        fn setPath(self: *StubScene, text: []const u8) void {
            const room = @min(text.len, self.path_buffer.len);
            @memcpy(self.path_buffer[0..room], text[0..room]);
            self.path_len = @intCast(room);
        }
    };

    const stub_scene_seed: [stub_scene_capacity]StubScene = .{
        StubScene.init("scenes/main.json", true),
        StubScene.init("scenes/level1.json", false),
        .{},
        .{},
        .{},
        .{},
        .{},
        .{},
    };

    /// Longest variable name the stub keeps.
    const stub_variable_name_len = 24;

    /// One variable in the stub's table.
    const StubVariable = struct {
        name_buffer: [stub_variable_name_len]u8 = @splat(0),
        name_len: u8 = 0,
        kind: enum { number, text, flag } = .number,
        number: f64 = 0,
        text_buffer: [48]u8 = @splat(0),
        text_len: u8 = 0,
        flag: bool = false,

        fn name(self: *const StubVariable) []const u8 {
            return self.name_buffer[0..self.name_len];
        }

        fn text(self: *const StubVariable) []const u8 {
            return self.text_buffer[0..self.text_len];
        }
    };

    const Record = struct {
        name: []u8,
        parent: ?Entity,
        /// Component name (a `component_specs` literal, never freed) -> fields JSON.
        components: std.StringArrayHashMapUnmanaged([]u8),
    };

    const LogLine = struct {
        level: []const u8,
        text: []u8,
    };

    /// One recorded event. Both strings that vary are owned; `kind` is a
    /// literal from the event vocabulary.
    const StubEvent = struct {
        frame: u64,
        kind: []const u8,
        entity: ?Entity,
        name: []const u8,
        detail_json: []u8,
    };

    /// Oldest log lines are dropped past this many.
    pub const log_capacity = 200;
    /// Largest scene file `loadScene` reads.
    pub const max_scene_bytes = 16 * 1024 * 1024;

    /// One component to seed an entity with.
    pub const ComponentJson = struct {
        name: []const u8,
        fields_json: []const u8,
    };

    /// Heap-allocates the stub (the `Ops` vtable needs a stable address) and
    /// seeds three entities. `io` is used for file work and the mutex.
    pub fn create(allocator: std.mem.Allocator, io: std.Io) error{OutOfMemory}!*StubOps {
        const self = try allocator.create(StubOps);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io };
        self.theme = ui_theme.default();
        self.strings = ui_strings.empty(allocator);
        errdefer self.deinitState();
        try self.seed();
        return self;
    }

    pub fn destroy(self: *StubOps) void {
        if (self.settings_document) |document| self.allocator.free(document);
        if (self.environment_scene) |scene| {
            scene.world.deinit();
            scene.registry.deinit();
            self.allocator.destroy(scene);
        }
        self.deinitState();
        self.allocator.destroy(self);
    }

    /// The `Ops` interface over this stub.
    pub fn ops(self: *StubOps) api.Ops {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// How many entities exist (for tests).
    pub fn entityCount(self: *StubOps) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.entities.count();
    }

    fn seed(self: *StubOps) error{OutOfMemory}!void {
        _ = try self.insertEntity("Main Camera", null, &.{
            .{ .name = "Transform", .fields_json = "{\"position\":[0,2,-6],\"rotation\":[0,0,0,1],\"scale\":[1,1,1]}" },
            .{ .name = "Camera", .fields_json = "{\"fov\":60,\"near\":0.1,\"far\":1000}" },
        });
        _ = try self.insertEntity("Sun", null, &.{
            .{ .name = "Transform", .fields_json = "{\"position\":[0,10,0],\"rotation\":[0.3,0,0,0.95],\"scale\":[1,1,1]}" },
            .{ .name = "Light", .fields_json = "{\"color\":[1,0.95,0.9,1],\"intensity\":3}" },
        });
        _ = try self.insertEntity("Crate", null, &.{
            .{ .name = "Transform", .fields_json = "{\"position\":[0,0.5,0],\"rotation\":[0,0,0,1],\"scale\":[1,1,1]}" },
            .{ .name = "MeshRenderer", .fields_json = "{\"mesh\":\"cube\",\"material\":\"wood\"}" },
            .{ .name = "Spinner", .fields_json = "{\"axis\":[0,1,0],\"degrees_per_second\":45}" },
        });
        try self.note("info", "stub ops ready: 3 seeded entities, no GPU device", .{});
    }

    fn insertEntity(self: *StubOps, name: []const u8, parent: ?Entity, components: []const ComponentJson) error{OutOfMemory}!Entity {
        var record: Record = .{ .name = try self.allocator.dupe(u8, name), .parent = parent, .components = .empty };
        errdefer self.freeRecord(&record);
        for (components) |component| {
            const spec = findSpec(component.name) orelse unreachable; // seeds name real specs
            const json = try self.allocator.dupe(u8, component.fields_json);
            errdefer self.allocator.free(json);
            try record.components.put(self.allocator, spec.name, json);
        }
        const entity = self.next_entity;
        try self.entities.put(self.allocator, entity, record);
        self.next_entity += 1;
        return entity;
    }

    fn freeRecord(self: *StubOps, record: *Record) void {
        self.allocator.free(record.name);
        for (record.components.values()) |json| self.allocator.free(json);
        record.components.deinit(self.allocator);
    }

    fn deinitState(self: *StubOps) void {
        for (self.entities.values()) |*record| self.freeRecord(record);
        self.entities.deinit(self.allocator);
        for (self.events.items) |event| self.allocator.free(event.detail_json);
        self.events.deinit(self.allocator);
        for (self.log_lines.items) |line| self.allocator.free(line.text);
        self.log_lines.deinit(self.allocator);
        self.selection.deinit(self.allocator);
        self.strings.deinit();
    }

    fn note(self: *StubOps, level: []const u8, comptime format: []const u8, format_args: anytype) error{OutOfMemory}!void {
        const text = try std.fmt.allocPrint(self.allocator, format, format_args);
        errdefer self.allocator.free(text);
        if (self.log_lines.items.len >= log_capacity) {
            const oldest = self.log_lines.orderedRemove(0);
            self.allocator.free(oldest.text);
        }
        try self.log_lines.append(self.allocator, .{ .level = level, .text = text });
    }

    /// Append to the trace, dropping the oldest past `log_capacity`. Takes
    /// ownership of `event.detail_json`.
    fn recordEvent(self: *StubOps, event: StubEvent) error{OutOfMemory}!void {
        if (self.events.items.len >= log_capacity) {
            const oldest = self.events.orderedRemove(0);
            self.allocator.free(oldest.detail_json);
        }
        self.events.append(self.allocator, event) catch |err| {
            self.allocator.free(event.detail_json);
            return err;
        };
    }

    fn fromCtx(ctx: *anyopaque) *StubOps {
        return @ptrCast(@alignCast(ctx));
    }

    const vtable: api.Ops.VTable = .{
        .listEntities = listEntitiesFn,
        .getEntity = getEntityFn,
        .spawn = spawnFn,
        .setComponent = setComponentFn,
        .removeComponent = removeComponentFn,
        .rename = renameFn,
        .destroy = destroyFn,
        .loadScene = loadSceneFn,
        .saveScene = saveSceneFn,
        .sceneJson = sceneJsonFn,
        .loadSceneWith = loadSceneWithFn,
        .listScenes = listScenesFn,
        .createScene = createSceneFn,
        .duplicateScene = duplicateSceneFn,
        .renameScene = renameSceneFn,
        .deleteScene = deleteSceneFn,
        .setStartScene = setStartSceneFn,
        .setActiveScene = setActiveSceneFn,
        .screenshot = screenshotFn,
        .capture = captureFn,
        .playSound = playSoundFn,
        .playCue = playCueFn,
        .setVariable = setVariableFn,
        .getVariables = getVariablesFn,
        .spawnNow = spawnNowFn,
        .setBusVolume = setBusVolumeFn,
        .getBuses = getBusesFn,
        .showScreen = showScreenFn,
        .hideScreen = hideScreenFn,
        .getScreens = getScreensFn,
        .screenLayout = screenLayoutFn,
        .screenCheck = screenCheckFn,
        .getTheme = getThemeFn,
        .listFonts = listFontsFn,
        .getWindowSettings = getWindowSettingsFn,
        .getPhysicsSettings = getPhysicsSettingsFn,
        .getAudioSettings = getAudioSettingsFn,
        .setAudioSettings = setAudioSettingsFn,
        .getRenderingSettings = getRenderingSettingsFn,
        .setRenderingSettings = setRenderingSettingsFn,
        .getMetadataSettings = getMetadataSettingsFn,
        .setMetadataSettings = setMetadataSettingsFn,
        .getSnapSettings = getSnapSettingsFn,
        .setSnapSettings = setSnapSettingsFn,
        .getEnvironment = getEnvironmentFn,
        .setEnvironment = setEnvironmentFn,
        .getArtStyle = getArtStyleFn,
        .editTrail = editTrailFn,
        .setArtStyle = setArtStyleFn,
        .listCameraBookmarks = listCameraBookmarksFn,
        .setCameraBookmark = setCameraBookmarkFn,
        .deleteCameraBookmark = deleteCameraBookmarkFn,
        .listTagColors = listTagColorsFn,
        .setTagColor = setTagColorFn,
        .setWindowSettings = setWindowSettingsFn,
        .setPhysicsSettings = setPhysicsSettingsFn,
        .setTheme = setThemeFn,
        .getStrings = getStringsFn,
        .setString = setStringFn,
        .getInputMap = getInputMapFn,
        .setInputMap = setInputMapFn,
        .saveGame = saveGameFn,
        .loadGame = loadGameFn,
        .listSaves = listSavesFn,
        .deleteSave = deleteSaveFn,
        .getProgress = getProgressFn,
        .resetProgress = resetProgressFn,
        .startLevel = startLevelFn,
        .importAsset = importAssetFn,
        .listAssets = listAssetsFn,
        .removeAsset = removeAssetFn,
        .importAssets = importAssetsFn,
        .fetchAsset = fetchAssetFn,
        .creditAsset = creditAssetFn,
        .makeSound = makeSoundFn,
        .makeMusic = makeMusicFn,
        .setPlayState = setPlayStateFn,
        .getPlayState = getPlayStateFn,
        .step = stepFn,
        .setTimeControls = setTimeControlsFn,
        .playFromHere = playFromHereFn,
        .restartFromCheckpoint = restartFromCheckpointFn,
        .logs = logsFn,
        .check = checkFn,
        .checkpoint = checkpointFn,
        .listPlayChanges = listPlayChangesFn,
        .keepPlayChanges = keepPlayChangesFn,
        .writePublishWorkflow = writePublishWorkflowFn,
        .writeAgentFiles = writeAgentFilesFn,
        .buildNative = buildNativeFn,
        .blenderStatus = blenderStatusFn,
        .setupBlender = setupBlenderFn,
        .blenderRun = blenderRunFn,
        .blenderRender = blenderRenderFn,
        .blenderExport = blenderExportFn,
        .blenderStages = blenderStagesFn,
        .artCheck = artCheckFn,
        .discardPlayChanges = discardPlayChangesFn,
        .schema = schemaFn,
        .howTo = howToFn,
        .injectInput = injectInputFn,
        .rumble = rumbleFn,
        .controllers = controllersFn,
        .playerSettings = playerSettingsFn,
        .subtitles = subtitlesFn,
        .checkColorblind = checkColorblindFn,
        .getState = getStateFn,
        .events = eventsFn,
        .probePixels = probePixelsFn,
        .runTests = runTestsFn,
        .bench = benchFn,
        .snapshot = snapshotFn,
        .loadSnapshot = loadSnapshotFn,
        .replay = replayFn,
        .listSnapshots = listSnapshotsFn,
        .listReplays = listReplaysFn,
        .getTimings = getTimingsFn,
        .netSimulate = netSimulateFn,
        .netStatus = netStatusFn,
        .fighterFrames = fighterFramesFn,
        .bakeVat = bakeVatFn,
        .getPerf = getPerfFn,
        .perfReport = perfReportFn,
        .memoryReport = memoryReportFn,
        .getPerfSettings = getPerfSettingsFn,
        .setPerfSettings = setPerfSettingsFn,
        .getNetSettings = getNetSettingsFn,
        .setNetSettings = setNetSettingsFn,
        .getSigning = getSigningFn,
        .setSigning = setSigningFn,
        .testSigning = testSigningFn,
        .checkEngineUpdate = checkEngineUpdateFn,
        .applyEngineUpdate = applyEngineUpdateFn,
        .rollbackEngineUpdate = rollbackEngineUpdateFn,
        .setUpdateChannel = setUpdateChannelFn,
        .listEngines = listEnginesFn,
        .fetchEngine = fetchEngineFn,
        .keepEngine = keepEngineFn,
        .upgradeProject = upgradeProjectFn,
        .behaviour = behaviourFn,
        .sampleSaves = sampleSavesFn,
        .reparent = reparentFn,
        .duplicate = duplicateFn,
        .listPrefabs = listPrefabsFn,
        .makePrefab = makePrefabFn,
        .instantiate = instantiateFn,
        .makeRagdoll = makeRagdollFn,
        .breakNow = breakNowFn,
        .ragdollPose = ragdollPoseFn,
        .crowdStats = crowdStatsFn,
        .clothStats = clothStatsFn,
        .animationStates = animationStatesFn,
        .animationGraph = animationGraphFn,
        .limbStats = limbStatsFn,
        .crowdSpawn = crowdSpawnFn,
        .crowdDamage = crowdDamageFn,
        .crowdQuery = crowdQueryFn,
        .applyPrefab = applyPrefabFn,
        .revertOverrides = revertOverridesFn,
        .transform = transformFn,
        .select = selectFn,
        .getSelection = getSelectionFn,
        .getDebugDraw = getDebugDrawFn,
        .setDebugDraw = setDebugDrawFn,
        .debugView = debugViewFn,
        .history = historyFn,
        .startHistory = startHistoryFn,
        .planRollback = planRollbackFn,
        .rollback = rollbackFn,
        .returnToLatest = returnToLatestFn,
        .saveVersion = saveVersionFn,
        .listVersions = listVersionsFn,
        .deleteVersion = deleteVersionFn,
        .fork = forkFn,
        .listForks = listForksFn,
        .planSwitch = planSwitchFn,
        .switchTo = switchToFn,
        .makeMainLine = makeMainLineFn,
        .keepBoth = keepBothFn,
        .compare = compareFn,
        .listAside = listAsideFn,
        .restoreAside = restoreAsideFn,
        .deleteAside = deleteAsideFn,
    };

    // ─── The harness (docs/TESTING.md) ───────────────────────────────────────
    //
    // The stub exists so an MCP client can be exercised with no project and no
    // GPU, so it answers the cheap harness tools for real (inject, state,
    // events, the tree ops) and refuses the ones that need an engine or a
    // device with `NotSupported` — which is exactly what the real session
    // answers on a machine without one, so a client that handles the stub
    // handles reality.

    fn injectInputFn(ctx: *anyopaque, request: api.InjectInputRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (request.kind != .mouse_move and request.name.len == 0) return error.InvalidField;
        try self.recordEvent(.{
            .frame = self.frame,
            .kind = "input",
            .entity = null,
            .name = "",
            .detail_json = try std.fmt.allocPrint(self.allocator, "{{\"kind\":\"{s}\",\"phase\":\"{s}\"}}", .{
                @tagName(request.kind),
                @tagName(request.phase),
            }),
        });
        self.injections += 1;
        try self.note("info", "inject_input: {s} \"{s}\" ({s})", .{ @tagName(request.kind), request.name, @tagName(request.phase) });
    }

    /// `controllers` on a host with two people at two pads.
    fn controllersFn(_: *anyopaque, allocator: std.mem.Allocator, request: api.ControllersRequest) api.Error!api.ControllersResult {
        if (request.controller) |number| {
            if (number < 1 or number > 2 or request.player.? > 2) return error.NotFound;
        }
        const rows = try allocator.alloc(api.ControllerInfo, 2);
        rows[0] = .{ .number = 1, .name = try allocator.dupe(u8, "Test Pad A"), .player = 1, .connected = true };
        rows[1] = .{ .number = 2, .name = try allocator.dupe(u8, "Test Pad B"), .player = 2, .connected = true };
        if (request.controller) |number| rows[number - 1].player = request.player.?;
        return .{ .local_players = 2, .in_match = false, .controllers = rows };
    }

    /// `player_settings` of a player who plays the game as it is: one control
    /// and one option, with whatever the request says about them.
    fn playerSettingsFn(_: *anyopaque, allocator: std.mem.Allocator, request: api.PlayerSettingsRequest) api.Error!api.PlayerSettings {
        if (request.option.len != 0 and !std.mem.eql(u8, request.option, "look.mouse")) return error.InvalidField;
        const arena_state = try api.newArena(allocator);
        errdefer api.freeArena(arena_state);
        const arena = arena_state.allocator();
        const keys = try arena.alloc([]const u8, 1);
        keys[0] = try arena.dupe(u8, request.input orelse "Space");
        const controls = try arena.alloc(api.ControlRow, 1);
        controls[0] = .{ .name = "Jump", .actions = &.{"jump"}, .keyboard = keys, .pad = &.{"south"}, .changed = request.input != null, .once = request.once orelse false };
        const options = try arena.alloc(api.PlayerOption, 1);
        options[0] = .{ .name = "look.mouse", .value = try arena.dupe(u8, request.value orelse "1"), .label = "Mouse speed", .takes = "a number from 0.1 to 5", .changed = request.value != null };
        return .{ .arena = arena_state, .player = request.player, .kept = "saves/player settings.json", .controls = controls, .options = options };
    }

    /// `subtitles` of a project with one sound, which says what the request
    /// has for it.
    fn subtitlesFn(_: *anyopaque, allocator: std.mem.Allocator, request: api.SubtitlesRequest) api.Error!api.Subtitles {
        const arena_state = try api.newArena(allocator);
        errdefer api.freeArena(arena_state);
        const arena = arena_state.allocator();
        const lines = try arena.alloc(api.SubtitleLine, 1);
        lines[0] = .{ .at = request.at orelse 0, .text = try arena.dupe(u8, request.text orelse "The gate is open."), .speaker = try arena.dupe(u8, request.speaker orelse "Mira") };
        const sounds = try arena.alloc(api.SubtitleSound, 1);
        sounds[0] = .{ .sound = try arena.dupe(u8, if (request.sound.len != 0) request.sound else "assets/voice/gate.wav"), .missing = false, .lines = lines };
        return .{
            .arena = arena_state,
            .refused = if (request.color != null and request.speaker == null) "say whose they are: speaker" else "",
            .place = request.place orelse .bottom,
            .speakers = &.{.{ .speaker = "Mira", .name = "Mira", .color = "#ffd37a" }},
            .sounds = sounds,
            .without = &.{"assets/sounds/step.wav"},
        };
    }

    /// `check_colorblind` of a picture with red berries on grass.
    fn checkColorblindFn(_: *anyopaque, allocator: std.mem.Allocator, request: api.ColorblindRequest) api.Error!api.ColorblindReport {
        const arena_state = try api.newArena(allocator);
        errdefer api.freeArena(arena_state);
        const arena = arena_state.allocator();
        if (!std.mem.endsWith(u8, request.picture, ".png")) return .{ .arena = arena_state, .refused = try std.fmt.allocPrint(arena, "{s} is not in the project (screenshot makes a picture)", .{request.picture}) };
        const alike = try arena.alloc(api.ColorPair, 1);
        alike[0] = .{
            .kind = .deutan,
            .first = .{ .color = .{ 92, 130, 40 }, .share = 0.41, .at = .{ 0.5, 0.75 } },
            .second = .{ .color = .{ 170, 90, 40 }, .share = 0.02, .at = .{ 0.8, 0.7 } },
            .others = 57.2,
            .theirs = 3.7,
            .helped = 34.5,
        };
        return .{
            .arena = arena_state,
            .width = 1280,
            .height = 720,
            .colors = 7,
            .alike = alike,
            .written = if (request.seen_by) |kind| try std.fmt.allocPrint(arena, "/project/.zigame/screenshots/shot.{t}.png", .{kind}) else "",
        };
    }

    /// `rumble` with no controllers behind it: the request is judged by the
    /// engine's own rule and written to the trace, exactly as a headless
    /// session does, and it reaches nothing.
    fn rumbleFn(ctx: *anyopaque, request: api.RumbleRequest) api.Error!api.RumbleResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const rumble = haptics.Rumble{ .low = request.low, .high = request.high, .seconds = request.seconds, .pad = request.pad, .player = request.player, .left = request.left, .right = request.right, .pattern = haptics.patternNamed(request.pattern) orelse .{}, .strength = request.strength };
        if (rumble.problem()) |problem| {
            try self.note("warn", "rumble: {s}", .{problem.describe()});
            return error.InvalidField;
        }
        var buffer: [haptics.max_detail_len]u8 = undefined;
        try self.recordEvent(.{
            .frame = self.frame,
            .kind = "rumble",
            .entity = null,
            .name = "",
            .detail_json = try self.allocator.dupe(u8, haptics.writeDetail(&buffer, rumble, .op, false)),
        });
        return .{ .connected = 0, .delivered = 0, .muted = false, .frame = self.frame };
    }

    fn getStateFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.StateRequest) api.Error!api.StateResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (request.entity) |entity| {
            if (!self.entities.contains(entity)) return error.NotFound;
        }
        var entities_json: []const u8 = try allocator.dupe(u8, "[]");
        if (request.entities or request.entity != null) {
            allocator.free(entities_json);
            var document: std.Io.Writer.Allocating = .init(allocator);
            defer document.deinit();
            var json: Stringify = .{ .writer = &document.writer };
            // An `Allocating` writer only ever fails by running out of memory,
            // which `Stringify` reports as `WriteFailed`; `api.Error` has no
            // such member, so it is named for what it is.
            writeEntityArray(self, &json, request) catch return error.OutOfMemory;
            entities_json = try allocator.dupe(u8, document.written());
        }
        return .{
            .digest = self.stateDigest(),
            .frame = self.frame,
            .play_state = self.play_state,
            .entity_count = @intCast(self.entities.count()),
            .entities_json = entities_json,
            .time_scale = self.time_scale,
            .pause_on_error = self.pause_on_error,
        };
    }

    fn writeEntityArray(self: *StubOps, json: *Stringify, request: api.StateRequest) Stringify.Error!void {
        {
            try json.beginArray();
            var it = self.entities.iterator();
            while (it.next()) |entry| {
                if (request.entity) |wanted| {
                    if (entry.key_ptr.* != wanted) continue;
                }
                try json.beginObject();
                try json.objectField("id");
                try json.write(entry.key_ptr.*);
                try json.objectField("name");
                try json.write(entry.value_ptr.name);
                try json.objectField("parent");
                try json.write(entry.value_ptr.parent);
                try json.objectField("components");
                try writeComponentsObject(entry.value_ptr.*, json);
                try json.endObject();
            }
            try json.endArray();
        }
    }

    /// A hash of every entity's name, parent and component JSON — the stub's
    /// answer to "is this the same state", built the same way for the same
    /// reason as the engine's (order-independent, values not bytes).
    fn stateDigest(self: *StubOps) u64 {
        var total: u64 = 0;
        var it = self.entities.iterator();
        while (it.next()) |entry| {
            var hasher: std.hash.Wyhash = .init(0x21_9A_3E_00);
            hasher.update(std.mem.asBytes(entry.key_ptr));
            hasher.update(entry.value_ptr.name);
            const parent: u64 = if (entry.value_ptr.parent) |value| value else std.math.maxInt(u64);
            hasher.update(std.mem.asBytes(&parent));
            var components = entry.value_ptr.components.iterator();
            var component_total: u64 = 0;
            while (components.next()) |component| {
                var inner: std.hash.Wyhash = .init(0x21_9A_3E_00);
                inner.update(component.key_ptr.*);
                inner.update(component.value_ptr.*);
                component_total +%= inner.final();
            }
            hasher.update(std.mem.asBytes(&component_total));
            total +%= hasher.final();
        }
        return total;
    }

    fn eventsFn(ctx: *anyopaque, allocator: std.mem.Allocator, filter: api.EventFilter) api.Error![]api.EventRecord {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var list: std.ArrayList(api.EventRecord) = .empty;
        errdefer list.deinit(allocator);
        const wanted = @min(@as(usize, filter.max), self.events.items.len);
        const start = self.events.items.len - wanted;
        for (self.events.items[start..], 0..) |event, index| {
            if (filter.since_frame) |since| {
                if (event.frame < since) continue;
            }
            if (filter.kind.len != 0 and !std.mem.eql(u8, filter.kind, event.kind)) continue;
            if (filter.entity) |entity| {
                if (event.entity != entity) continue;
            }
            try list.append(allocator, .{
                .frame = event.frame,
                .seq = start + index,
                .kind = try allocator.dupe(u8, event.kind),
                .entity = event.entity,
                .entity_name = try allocator.dupe(u8, event.name),
                .detail_json = try allocator.dupe(u8, event.detail_json),
            });
        }
        return list.toOwnedSlice(allocator);
    }

    fn probePixelsFn(ctx: *anyopaque, request: api.ProbeRequest) api.Error!api.ProbeResult {
        const self = fromCtx(ctx);
        _ = request;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("warning", "probe_pixels: the stub has no renderer", .{}) catch {};
        return error.NotSupported;
    }

    fn bakeVatFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.BakeVatRequest) api.Error!api.BakeVatResult {
        const self = fromCtx(ctx);
        _ = allocator;
        _ = request;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("warning", "bake_vat: the stub has no project to read a model from", .{}) catch {};
        return error.NotSupported;
    }

    fn fighterFramesFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.FighterFramesRequest) api.Error!api.FighterFramesResult {
        const self = fromCtx(ctx);
        _ = allocator;
        _ = request;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("warning", "fighter_frames: the stub has no project to read a moveset from", .{}) catch {};
        return error.NotSupported;
    }

    fn runTestsFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.TestRunRequest) api.Error!api.TestRunResult {
        const self = fromCtx(ctx);
        _ = allocator;
        _ = request;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("warning", "run_tests: the stub has no project to run tests from", .{}) catch {};
        return error.NotSupported;
    }

    fn benchFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.BenchRequest) api.Error!api.BenchResult {
        const self = fromCtx(ctx);
        _ = allocator;
        _ = request;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("warning", "bench: the stub has no engine to measure", .{}) catch {};
        return error.NotSupported;
    }

    fn snapshotFn(ctx: *anyopaque, request: api.SnapshotRequest) api.Error!void {
        const self = fromCtx(ctx);
        if (request.name.len == 0) return error.InvalidField;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("warning", "snapshot: the stub keeps no snapshots", .{}) catch {};
        return error.NotSupported;
    }

    fn loadSnapshotFn(ctx: *anyopaque, name: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        if (name.len == 0) return error.InvalidField;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return error.NotFound;
    }

    fn replayFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.ReplayRequest) api.Error!api.ReplayResult {
        const self = fromCtx(ctx);
        _ = allocator;
        if (request.path.len == 0) return error.InvalidField;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("warning", "replay: the stub has no simulation to re-run", .{}) catch {};
        return error.NotSupported;
    }

    /// The stub keeps no files, so the two lists are honestly empty rather
    /// than unsupported: "there are no snapshots" is a true answer, and it is
    /// what lets a client exercise the empty case.
    fn listSnapshotsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.SnapshotSummary {
        _ = fromCtx(ctx);
        return allocator.alloc(api.SnapshotSummary, 0);
    }

    fn listReplaysFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.ReplaySummary {
        _ = fromCtx(ctx);
        return allocator.alloc(api.ReplaySummary, 0);
    }

    fn netSimulateFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.NetSimulateRequest) api.Error!api.NetSimulateResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        _ = request;
        _ = allocator;
        self.note("warning", "net_simulate: the stub has no project to run peers of", .{}) catch {};
        return error.NotSupported;
    }

    fn netStatusFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.NetStatus {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        _ = allocator;
        self.note("warning", "net_status: the stub hosts no network session", .{}) catch {};
        return error.NotSupported;
    }

    fn getTimingsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.BenchResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("warning", "get_timings: the stub ticks no systems", .{}) catch {};
        return .{
            .frames = 0,
            .ms_per_frame = 0,
            .worst_frame_ms = 0,
            .systems = try allocator.alloc(api.BenchSystem, 0),
            .entities = @intCast(self.entities.count()),
            .draw_calls = 0,
            .allocations_per_frame = 0,
            .baseline_ms_per_frame = null,
            .regressed = false,
            .regression_ratio = 0,
            .regressed_system = "",
        };
    }

    fn perfReportFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.PerfReportRequest) api.Error!api.PerfReport {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("warning", "perf report: the stub plays nothing ({d} frames asked for)", .{request.frames}) catch {};
        const arena = try api.newArena(allocator);
        errdefer api.freeArena(arena);
        const budget_ms = @import("../project/perf_settings.zig").default_budget_ms;
        return .{ .arena = arena, .report = try @import("../harness/frame_report.zig").judge(arena.allocator(), &.{ .budget_ms = budget_ms }) };
    }

    fn memoryReportFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.MemoryReportRequest) api.Error!api.MemoryReport {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("warning", "memory report: the stub keeps nothing ({d} frames asked for)", .{request.frames}) catch {};
        const arena = try api.newArena(allocator);
        errdefer api.freeArena(arena);
        return .{ .arena = arena, .report = try @import("../harness/memory_report.zig").judge(arena.allocator(), &.{ .moments = &.{} }) };
    }

    fn getPerfFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.PerfResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("warning", "get_perf: the stub ticks no systems and renders nothing", .{}) catch {};
        return .{
            .budget_ms = @import("../project/perf_settings.zig").default_budget_ms,
            .playing = false,
            .frames = 0,
            .ms_per_frame = 0,
            .worst_frame_ms = 0,
            .last_frame_ms = 0,
            .window_frames = 0,
            .over_budget_frames = 0,
            .systems = try allocator.alloc(api.PerfSystem, 0),
            .entities = @intCast(self.entities.count()),
            .draw_calls = 0,
            .triangles = 0,
            .allocations_per_frame = 0,
            .memory_bytes = 0,
            .peak_memory_bytes = 0,
            .warnings = try allocator.alloc(api.PerfWarning, 0),
        };
    }

    fn getPerfSettingsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const parsed = @import("../project/manifest.zig").parse(allocator, self.settings_document orelse "{\"name\":\"Stub\"}") catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        defer parsed.deinit();
        const value: @import("../project/perf_settings.zig").Settings = parsed.value.perf orelse .{};
        return value.json(allocator);
    }

    /// No machine behind the stub: nothing is set up, and the text on what
    /// unsigned builds meet is still there to read.
    fn getSigningFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        const self = fromCtx(ctx);
        return @import("../package/signing.zig").statusJson(allocator, self.io, .{}) catch error.OutOfMemory;
    }

    /// The stub has no person's machine to write a signing setup on.
    fn setSigningFn(ctx: *anyopaque, json: []const u8) api.Error!void {
        _ = ctx;
        _ = json;
        return error.NotSupported;
    }

    /// …nor a certificate to test.
    fn testSigningFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        _ = ctx;
        _ = allocator;
        return error.NotSupported;
    }

    /// …nor an editor whose version check it could report.
    fn checkEngineUpdateFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        _ = ctx;
        _ = allocator;
        return error.NotSupported;
    }
    fn applyEngineUpdateFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        _ = ctx;
        _ = allocator;
        return error.NotSupported;
    }
    fn setUpdateChannelFn(ctx: *anyopaque, allocator: std.mem.Allocator, channel: []const u8) api.Error![]u8 {
        _ = ctx;
        _ = allocator;
        _ = channel;
        return error.NotSupported;
    }

    fn rollbackEngineUpdateFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        _ = ctx;
        _ = allocator;
        return error.NotSupported;
    }
    fn listEnginesFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        _ = ctx;
        _ = allocator;
        return error.NotSupported;
    }
    fn upgradeProjectFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.UpgradeRequest) api.Error![]u8 {
        _ = ctx;
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }
    fn behaviourFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.BehaviourRequest) api.Error![]u8 {
        _ = ctx;
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }
    fn sampleSavesFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.SampleSavesRequest) api.Error![]u8 {
        _ = ctx;
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }
    fn keepEngineFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        _ = ctx;
        _ = allocator;
        return error.NotSupported;
    }
    fn fetchEngineFn(ctx: *anyopaque, allocator: std.mem.Allocator, version: []const u8) api.Error![]u8 {
        _ = ctx;
        _ = allocator;
        _ = version;
        return error.NotSupported;
    }

    fn getNetSettingsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const parsed = @import("../project/manifest.zig").parse(allocator, self.settings_document orelse "{\"name\":\"Stub\"}") catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        defer parsed.deinit();
        return parsed.value.netSettings().json(allocator);
    }

    fn setNetSettingsFn(ctx: *anyopaque, json: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const patch = @import("../project/net_settings.zig").manifestPatch(self.allocator, json) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        defer self.allocator.free(patch);
        const candidate = @import("../project/json_patch.zig").mergeBytes(self.allocator, self.settings_document orelse "{\"name\":\"Stub\"}", patch) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        errdefer self.allocator.free(candidate);
        const parsed = @import("../project/manifest.zig").parse(self.allocator, candidate) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        parsed.deinit();
        if (self.settings_document) |previous| self.allocator.free(previous);
        self.settings_document = candidate;
        self.mutations += 1;
    }

    fn setPerfSettingsFn(ctx: *anyopaque, json: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const patch = @import("../project/perf_settings.zig").manifestPatch(self.allocator, json) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        defer self.allocator.free(patch);
        const candidate = @import("../project/json_patch.zig").mergeBytes(self.allocator, self.settings_document orelse "{\"name\":\"Stub\"}", patch) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        errdefer self.allocator.free(candidate);
        const parsed = @import("../project/manifest.zig").parse(self.allocator, candidate) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        parsed.deinit();
        if (self.settings_document) |previous| self.allocator.free(previous);
        self.settings_document = candidate;
        self.mutations += 1;
    }

    fn reparentFn(ctx: *anyopaque, request: api.ReparentRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const record = self.entities.getPtr(request.entity) orelse return error.NotFound;
        if (request.parent) |parent| {
            if (!self.entities.contains(parent)) return error.NotFound;
            if (parent == request.entity) return error.InvalidField;
            // Walk up from the proposed parent: meeting the entity is a cycle.
            var walker: ?Entity = parent;
            var guard: usize = 0;
            while (walker) |current| {
                if (current == request.entity) return error.InvalidField;
                guard += 1;
                if (guard > 1024) return error.InvalidField;
                walker = (self.entities.get(current) orelse break).parent;
            }
        }
        record.parent = request.parent;
        self.mutations += 1;
        // The stub keeps no sibling order; the index is logged so a client
        // test can see the tool carried it through.
        try self.note("info", "reparent: {d} under {?d} at {?d}", .{ request.entity, request.parent, request.index });
    }

    /// The one prefab the stub knows: enough for a
    /// client to list it, drop an instance in, apply and revert, with every
    /// call counted as a mutation like the engine's.
    const stub_prefab_path = "prefabs/crate.json";

    fn listPrefabsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.PrefabSummary {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const list = try allocator.alloc(api.PrefabSummary, 1);
        errdefer allocator.free(list);
        const path = try allocator.dupe(u8, stub_prefab_path);
        errdefer allocator.free(path);
        const name = try allocator.dupe(u8, "Crate");
        errdefer allocator.free(name);
        list[0] = .{ .path = path, .name = name, .entities = 2, .used_by = self.prefab_instances, .in_scene = self.prefab_instances, .problem = try allocator.dupe(u8, "") };
        return list;
    }

    fn makePrefabFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.MakePrefabRequest) api.Error!api.MadePrefab {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const record = self.entities.get(request.entity) orelse return error.NotFound;
        const path = if (request.path) |given|
            try allocator.dupe(u8, given)
        else
            try std.fmt.allocPrint(allocator, "prefabs/{s}.json", .{record.name});
        self.mutations += 1;
        try self.note("info", "make_prefab: {d} -> {s}", .{ request.entity, path });
        return .{ .path = path, .entity = request.entity, .cleared = 0 };
    }

    /// `make_ragdoll`: the stub has no physics or components, so it says so.
    fn makeRagdollFn(ctx: *anyopaque, request: api.MakeRagdollRequest) api.Error!Entity {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.note("warn", "make_ragdoll {s}: the stub has no components", .{request.name orelse "Ragdoll"});
        return error.NotSupported;
    }

    /// `break_now`: nothing here to shatter.
    fn breakNowFn(ctx: *anyopaque, entity: Entity) api.Error!u32 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.note("warn", "break_now {d}: the stub has no physics", .{entity});
        return error.NotSupported;
    }

    /// `ragdoll_pose`: no ragdoll in the stub.
    fn ragdollPoseFn(ctx: *anyopaque, request: api.RagdollPoseRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.note("warn", "ragdoll_pose {d}: the stub has no components", .{request.entity});
        return error.NotSupported;
    }

    /// `crowd_stats`: the stub has no crowds, so the list is empty.
    fn crowdStatsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.CrowdStats {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("info", "crowd_stats: the stub simulates no crowds", .{}) catch {};
        return .{ .threads = 1, .crowds = try allocator.alloc(api.CrowdStat, 0) };
    }

    /// `cloth_stats`: the stub simulates no cloth garments, so the list is empty.
    fn clothStatsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.ClothStats {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("info", "cloth_stats: the stub simulates no cloth", .{}) catch {};
        return .{ .cloths = try allocator.alloc(api.ClothStat, 0) };
    }

    /// `animation_states`: the stub plays no animation, so no entity has a machine.
    fn animationStatesFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.AnimationStatesRequest) api.Error!api.AnimationStatesReport {
        _ = allocator;
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("error", "animation_states: the stub has no AnimationStates on {d}", .{request.entity}) catch {};
        return error.InvalidComponent;
    }

    /// `animation_graph`: the stub draws nothing.
    fn animationGraphFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.AnimationGraphRequest) api.Error!api.AnimationGraphResult {
        _ = allocator;
        _ = request;
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("error", "animation_graph: the stub has no renderer", .{}) catch {};
        return error.NotSupported;
    }

    /// `limb_stats`: the stub has no world, so no limbs.
    fn limbStatsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.LimbStats {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("info", "limb_stats: the stub has no limbs", .{}) catch {};
        return .{ .playing = false, .limbs = try allocator.alloc(api.LimbStat, 0) };
    }

    /// `crowd_spawn`, `crowd_damage`, `crowd_query`: no crowd to reach.
    fn crowdSpawnFn(ctx: *anyopaque, request: api.CrowdSpawnRequest) api.Error!api.CrowdSpawnResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.note("warn", "crowd_spawn {d}: the stub simulates no crowds", .{request.entity});
        return error.NotSupported;
    }

    fn crowdDamageFn(ctx: *anyopaque, request: api.CrowdDamageRequest) api.Error!api.CrowdDamageResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.note("warn", "crowd_damage {d}: the stub simulates no crowds", .{request.entity});
        return error.NotSupported;
    }

    fn crowdQueryFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.CrowdQueryRequest) api.Error!api.CrowdQueryResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        _ = allocator;
        try self.note("warn", "crowd_query {d}: the stub simulates no crowds", .{request.entity});
        return error.NotSupported;
    }

    fn instantiateFn(ctx: *anyopaque, request: api.InstantiateRequest) api.Error!Entity {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!std.mem.eql(u8, request.path, stub_prefab_path)) return error.NotFound;
        if (request.parent) |parent| {
            if (!self.entities.contains(parent)) return error.NotFound;
        }
        var position = request.position orelse [3]f32{ 0, 0, 0 };
        // The stub's crate is a 1 m cube on its origin: standing on a point
        // lifts it by half a metre, as the engine's footprint would.
        if (request.standing) position[1] += 0.5;
        const transform = try std.fmt.allocPrint(self.allocator, "{{\"position\":[{d},{d},{d}],\"rotation\":[0,0,0,1],\"scale\":[1,1,1]}}", .{ position[0], position[1], position[2] });
        var record: Record = .{ .name = try self.allocator.dupe(u8, request.name orelse "Crate"), .parent = request.parent, .components = .empty };
        errdefer self.freeRecord(&record);
        record.components.put(self.allocator, "Transform", transform) catch |err| {
            self.allocator.free(transform);
            return err;
        };
        const entity = self.next_entity;
        try self.entities.put(self.allocator, entity, record);
        self.next_entity += 1;
        self.prefab_instances += 1;
        self.mutations += 1;
        try self.note("info", "instantiate {s} -> entity {d}", .{ request.path, entity });
        return entity;
    }

    fn applyPrefabFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.ApplyPrefabRequest) api.Error!api.AppliedPrefab {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.entities.contains(request.entity)) return error.NotFound;
        self.mutations += 1;
        try self.note("info", "apply_prefab: {d} -> {s}", .{ request.entity, stub_prefab_path });
        return .{ .path = try allocator.dupe(u8, stub_prefab_path), .instances = self.prefab_instances -| 1 };
    }

    fn revertOverridesFn(ctx: *anyopaque, request: api.RevertOverridesRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.entities.contains(request.entity)) return error.NotFound;
        self.mutations += 1;
        try self.note("info", "revert_overrides: {d} {s}.{s}", .{ request.entity, request.component orelse "*", request.field orelse "*" });
    }

    fn duplicateFn(ctx: *anyopaque, allocator: std.mem.Allocator, entities: []const Entity) api.Error![]Entity {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (entities) |entity| {
            if (!self.entities.contains(entity)) return error.NotFound;
        }
        var made: std.ArrayList(Entity) = .empty;
        errdefer made.deinit(allocator);
        for (entities) |entity| {
            const source = self.entities.get(entity).?;
            var name_buffer: [128]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buffer, "{s}_2", .{source.name}) catch source.name;
            var record: Record = .{ .name = try self.allocator.dupe(u8, name), .parent = source.parent, .components = .empty };
            errdefer self.freeRecord(&record);
            var components = source.components.iterator();
            while (components.next()) |component| {
                const json = try self.allocator.dupe(u8, component.value_ptr.*);
                errdefer self.allocator.free(json);
                try record.components.put(self.allocator, component.key_ptr.*, json);
            }
            const copy = self.next_entity;
            try self.entities.put(self.allocator, copy, record);
            self.next_entity += 1;
            try made.append(allocator, copy);
        }
        self.mutations += @intCast(made.items.len);
        return made.toOwnedSlice(allocator);
    }

    // ─── Transform and selection ─────────────────────────────────────────────
    //
    // The stub keeps a component as its JSON text rather than as a struct, so
    // there is no `Transform` to move and `transform` refuses — the same answer
    // a session without the component registered would give. The SELECTION is
    // real: it is a list of entity ids and nothing else, which is exactly what
    // an MCP client needs to exercise `select` -> `get_selection` ->
    // `zigame://selection`.

    fn transformFn(ctx: *anyopaque, request: api.TransformRequest) api.Error!void {
        const self = fromCtx(ctx);
        _ = request;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("warning", "transform: the stub holds components as text, not as a Transform", .{}) catch {};
        return error.NotSupported;
    }

    fn selectFn(ctx: *anyopaque, request: api.SelectRequest) api.Error!void {
        const self = fromCtx(ctx);
        // The filter half, over what a stub entity has: a name and a `Tag`.
        if (request.filter) |text| {
            if (request.entities.len > 0) return error.InvalidField;
            const entity_filter = @import("../scene/entity_filter.zig");
            const filter = entity_filter.Filter.parse(text);
            var found: std.ArrayList(Entity) = .empty;
            defer found.deinit(self.allocator);
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                for (self.entities.keys(), self.entities.values()) |entity, *record| {
                    const hit = switch (filter.kind) {
                        .all => return error.InvalidField,
                        .name => letters.contains(record.name, filter.needle),
                        .tag => letters.contains(recordTag(arena.allocator(), record) orelse continue, filter.needle),
                        .id => filter.id != null and filter.id.? == entity,
                        .layer, .component => return error.NotSupported,
                    };
                    if (hit) try found.append(self.allocator, entity);
                }
            }
            std.mem.sort(Entity, found.items, {}, std.sort.asc(Entity));
            return selectFn(ctx, .{ .entities = found.items, .primary = request.primary });
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (request.entities) |entity| {
            if (!self.entities.contains(entity)) return error.NotFound;
        }
        if (request.primary) |primary| {
            var found = false;
            for (request.entities) |entity| {
                if (entity == primary) found = true;
            }
            if (!found) return error.InvalidField;
        }
        self.selection.clearRetainingCapacity();
        try self.selection.appendSlice(self.allocator, request.entities);
        self.selection_primary = request.primary orelse
            (if (request.entities.len > 0) request.entities[0] else null);
        try self.note("info", "select: {d} entities", .{request.entities.len});
    }

    fn getSelectionFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.SelectionResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var names: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (names.items) |name| allocator.free(name);
            names.deinit(allocator);
        }
        for (self.selection.items) |entity| {
            const record = self.entities.get(entity) orelse continue;
            try names.append(allocator, try allocator.dupe(u8, record.name));
        }
        return .{
            .primary = self.selection_primary,
            .entities = try allocator.dupe(Entity, self.selection.items),
            .names = try names.toOwnedSlice(allocator),
        };
    }

    fn getDebugDrawFn(ctx: *anyopaque) api.Error!api.DebugDraw {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.debug_draw;
    }

    fn setDebugDrawFn(ctx: *anyopaque, request: api.DebugDrawRequest) api.Error!api.DebugDraw {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.debug_draw = (request.only orelse self.debug_draw).with(request.show).without(request.hide);
        return self.debug_draw;
    }

    fn debugViewFn(ctx: *anyopaque, change: ?api.DebugView) api.Error!api.DebugView {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (change) |view| self.debug_view = view;
        return self.debug_view;
    }

    // ─── Checkpoint history (docs/HISTORY.md) ────────────────────────────────
    //
    // The stub has no project and no git repository, so there is no history to
    // answer with: every call refuses with `NotSupported`, which is exactly what
    // the real session answers for a project folder that is not the root of its
    // own repository. A client that handles this handles reality. The point of
    // having them at all is the vtable: the contract has one implementation per
    // capability, and a missing one is a compile error rather than a surprise
    // at run time.

    fn historyFn(ctx: *anyopaque, allocator: std.mem.Allocator, options: api.HistoryOptions) api.HistoryError!api.HistoryLog {
        const self = fromCtx(ctx);
        _ = allocator;
        _ = options;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("warning", "history: the stub has no project repository", .{}) catch {};
        return error.NotSupported;
    }

    fn startHistoryFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.HistoryError!api.CheckpointResult {
        _ = fromCtx(ctx);
        _ = allocator;
        return error.NotSupported;
    }

    fn planRollbackFn(ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8) api.HistoryError!api.RollbackPlan {
        _ = fromCtx(ctx);
        _ = allocator;
        _ = id;
        return error.NotSupported;
    }

    fn rollbackFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.RollbackRequest) api.HistoryError!api.RollbackResult {
        _ = fromCtx(ctx);
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }

    fn returnToLatestFn(ctx: *anyopaque, allocator: std.mem.Allocator, choices: api.RollbackChoices) api.HistoryError!api.RollbackResult {
        _ = fromCtx(ctx);
        _ = allocator;
        _ = choices;
        return error.NotSupported;
    }

    fn saveVersionFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.SaveVersionRequest) api.HistoryError![]u8 {
        _ = fromCtx(ctx);
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }

    fn listVersionsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.HistoryError!api.VersionList {
        _ = fromCtx(ctx);
        _ = allocator;
        return error.NotSupported;
    }

    fn deleteVersionFn(ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8) api.HistoryError!void {
        _ = fromCtx(ctx);
        _ = allocator;
        _ = name;
        return error.NotSupported;
    }

    fn forkFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.ForkRequest) api.HistoryError![]u8 {
        _ = fromCtx(ctx);
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }

    fn listForksFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.HistoryError!api.ForkList {
        _ = fromCtx(ctx);
        _ = allocator;
        return error.NotSupported;
    }

    fn planSwitchFn(ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8) api.HistoryError!api.RollbackPlan {
        _ = fromCtx(ctx);
        _ = allocator;
        _ = name;
        return error.NotSupported;
    }

    fn switchToFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.SwitchRequest) api.HistoryError!api.SwitchResult {
        _ = fromCtx(ctx);
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }

    fn makeMainLineFn(ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8) api.HistoryError!api.MakeMainLineResult {
        _ = fromCtx(ctx);
        _ = allocator;
        _ = name;
        return error.NotSupported;
    }

    fn keepBothFn(ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8) api.HistoryError!api.KeepBothResult {
        _ = fromCtx(ctx);
        _ = allocator;
        _ = name;
        return error.NotSupported;
    }

    fn compareFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.CompareRequest) api.HistoryError!api.Comparison {
        _ = fromCtx(ctx);
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }

    fn listAsideFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.HistoryError!api.AsideList {
        _ = fromCtx(ctx);
        _ = allocator;
        return error.NotSupported;
    }

    fn restoreAsideFn(ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8) api.HistoryError!api.RestoreResult {
        _ = fromCtx(ctx);
        _ = allocator;
        _ = id;
        return error.NotSupported;
    }

    fn deleteAsideFn(_: *anyopaque, _: std.mem.Allocator, _: []const u8) api.HistoryError!api.DeletedAside {
        return error.NotSupported;
    }

    // ─── JSON helpers ────────────────────────────────────────────────────────

    fn parseObject(arena: std.mem.Allocator, text: []const u8) api.Error!std.json.ObjectMap {
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJson,
        };
        return switch (value) {
            .object => |object| object,
            else => error.InvalidJson,
        };
    }

    /// `base_json` (defaults or the stored fields) overlaid with `patch`, checked
    /// against the spec's field names, re-serialised into `gpa` memory.
    fn mergeFields(
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        spec: ComponentSpec,
        base_json: []const u8,
        patch: std.json.ObjectMap,
    ) api.Error![]u8 {
        var merged = try parseObject(arena, base_json);
        var it = patch.iterator();
        while (it.next()) |entry| {
            if (!spec.hasField(entry.key_ptr.*)) return error.InvalidField;
            try merged.put(arena, entry.key_ptr.*, entry.value_ptr.*);
        }
        return Stringify.valueAlloc(gpa, std.json.Value{ .object = merged }, .{});
    }

    fn writeComponentsObject(record: Record, json: *Stringify) Stringify.Error!void {
        try json.beginObject();
        var it = record.components.iterator();
        while (it.next()) |entry| {
            try json.objectField(entry.key_ptr.*);
            try json.print("{s}", .{entry.value_ptr.*});
        }
        try json.endObject();
    }

    fn writeScene(self: *StubOps, json: *Stringify) Stringify.Error!void {
        try json.beginObject();
        try json.objectField("entities");
        try json.beginArray();
        var it = self.entities.iterator();
        while (it.next()) |entry| {
            try json.beginObject();
            try json.objectField("id");
            try json.write(entry.key_ptr.*);
            try json.objectField("name");
            try json.write(entry.value_ptr.name);
            try json.objectField("parent");
            try json.write(entry.value_ptr.parent);
            try json.objectField("components");
            try writeComponentsObject(entry.value_ptr.*, json);
            try json.endObject();
        }
        try json.endArray();
        try json.endObject();
    }

    fn ensureParentDir(self: *StubOps, path: []const u8) api.Error!void {
        const dir = std.fs.path.dirname(path) orelse return;
        std.Io.Dir.cwd().createDirPath(self.io, dir) catch return error.IoFailed;
    }

    // ─── Ops ─────────────────────────────────────────────────────────────────

    fn listEntitiesFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.EntitySummary {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const summaries = try allocator.alloc(api.EntitySummary, self.entities.count());
        var it = self.entities.iterator();
        var index: usize = 0;
        while (it.next()) |entry| : (index += 1) {
            const names = try allocator.alloc([]const u8, entry.value_ptr.components.count());
            for (entry.value_ptr.components.keys(), names) |key, *name| name.* = try allocator.dupe(u8, key);
            summaries[index] = .{
                .id = entry.key_ptr.*,
                .name = try allocator.dupe(u8, entry.value_ptr.name),
                .components = names,
            };
        }
        return summaries;
    }

    fn getEntityFn(ctx: *anyopaque, allocator: std.mem.Allocator, entity: Entity) api.Error!api.EntityDetail {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const record = self.entities.get(entity) orelse return error.NotFound;
        var children: std.ArrayList(Entity) = .empty;
        var it = self.entities.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.parent == entity) try children.append(allocator, entry.key_ptr.*);
        }
        var allocating: std.Io.Writer.Allocating = .init(allocator);
        var json: Stringify = .{ .writer = &allocating.writer };
        writeComponentsObject(record, &json) catch return error.OutOfMemory;
        return .{
            .id = entity,
            .name = try allocator.dupe(u8, record.name),
            .parent = record.parent,
            .children = try children.toOwnedSlice(allocator),
            .components_json = try allocating.toOwnedSlice(),
        };
    }

    fn spawnFn(ctx: *anyopaque, request: api.SpawnRequest) api.Error!Entity {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (request.parent) |parent| {
            if (!self.entities.contains(parent)) return error.NotFound;
        }
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const object = try parseObject(arena, request.components_json);

        var record: Record = .{ .name = try self.allocator.dupe(u8, request.name), .parent = request.parent, .components = .empty };
        errdefer self.freeRecord(&record);
        var it = object.iterator();
        while (it.next()) |entry| {
            const spec = findSpec(entry.key_ptr.*) orelse return error.InvalidComponent;
            const fields = switch (entry.value_ptr.*) {
                .object => |fields| fields,
                else => return error.InvalidField,
            };
            const json = try mergeFields(self.allocator, arena, spec, spec.defaults_json, fields);
            errdefer self.allocator.free(json);
            try record.components.put(self.allocator, spec.name, json);
        }
        const entity = self.next_entity;
        try self.entities.put(self.allocator, entity, record);
        self.next_entity += 1;
        self.mutations += 1;
        try self.note("info", "spawn \"{s}\" -> entity {d} ({d} components)", .{ request.name, entity, record.components.count() });
        return entity;
    }

    fn setComponentFn(ctx: *anyopaque, request: api.SetComponentRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const record = self.entities.getPtr(request.entity) orelse return error.NotFound;
        const spec = findSpec(request.component) orelse return error.InvalidComponent;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const patch = try parseObject(arena, request.fields_json);
        const base_json = record.components.get(spec.name) orelse spec.defaults_json;
        const merged = try mergeFields(self.allocator, arena, spec, base_json, patch);
        errdefer self.allocator.free(merged);
        if (record.components.fetchSwapRemove(spec.name)) |previous| self.allocator.free(previous.value);
        try record.components.put(self.allocator, spec.name, merged);
        self.mutations += 1;
        try self.note("info", "set_component {s} on entity {d}", .{ spec.name, request.entity });
    }

    fn removeComponentFn(ctx: *anyopaque, entity: Entity, component: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const record = self.entities.getPtr(entity) orelse return error.NotFound;
        const removed = record.components.fetchSwapRemove(component) orelse return error.NotFound;
        self.allocator.free(removed.value);
        self.mutations += 1;
        try self.note("info", "remove_component {s} from entity {d}", .{ component, entity });
    }

    fn renameFn(ctx: *anyopaque, entity: Entity, name: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const record = self.entities.getPtr(entity) orelse return error.NotFound;
        const owned = try self.allocator.dupe(u8, name);
        self.allocator.free(record.name);
        record.name = owned;
        self.mutations += 1;
        try self.note("info", "rename entity {d} to \"{s}\"", .{ entity, name });
    }

    fn destroyFn(ctx: *anyopaque, entity: Entity) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.entities.contains(entity)) return error.NotFound;
        try self.destroyRecursive(entity);
        self.mutations += 1;
        try self.note("warn", "destroy entity {d}", .{entity});
    }

    fn destroyRecursive(self: *StubOps, entity: Entity) error{OutOfMemory}!void {
        var children: std.ArrayList(Entity) = .empty;
        defer children.deinit(self.allocator);
        var it = self.entities.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.parent == entity) try children.append(self.allocator, entry.key_ptr.*);
        }
        for (children.items) |child| try self.destroyRecursive(child);
        if (self.entities.fetchOrderedRemove(entity)) |removed| {
            var record = removed.value;
            self.freeRecord(&record);
        }
    }

    fn loadSceneFn(ctx: *anyopaque, path: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(max_scene_bytes)) catch |err| switch (err) {
            error.FileNotFound => return error.NotFound,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        const root = try parseObject(arena, text);
        const entities_value = root.get("entities") orelse return error.InvalidJson;
        const entities = switch (entities_value) {
            .array => |array| array,
            else => return error.InvalidJson,
        };

        var loaded: std.AutoArrayHashMapUnmanaged(Entity, Record) = .empty;
        var highest: Entity = 0;
        errdefer {
            for (loaded.values()) |*record| self.freeRecord(record);
            loaded.deinit(self.allocator);
        }
        for (entities.items) |item| {
            const object = switch (item) {
                .object => |object| object,
                else => return error.InvalidJson,
            };
            const id_value = object.get("id") orelse return error.InvalidJson;
            const id: Entity = switch (id_value) {
                .integer => |integer| if (integer >= 0 and integer < std.math.maxInt(Entity)) @intCast(integer) else return error.InvalidJson,
                else => return error.InvalidJson,
            };
            const name_value = object.get("name") orelse return error.InvalidJson;
            const name = switch (name_value) {
                .string => |string| string,
                else => return error.InvalidJson,
            };
            const parent: ?Entity = if (object.get("parent")) |parent_value| switch (parent_value) {
                .null => null,
                .integer => |integer| if (integer >= 0 and integer < std.math.maxInt(Entity)) @intCast(integer) else return error.InvalidJson,
                else => return error.InvalidJson,
            } else null;
            var record: Record = .{ .name = try self.allocator.dupe(u8, name), .parent = parent, .components = .empty };
            errdefer self.freeRecord(&record);
            if (object.get("components")) |components_value| {
                const components = switch (components_value) {
                    .object => |components| components,
                    else => return error.InvalidJson,
                };
                var it = components.iterator();
                while (it.next()) |entry| {
                    const spec = findSpec(entry.key_ptr.*) orelse return error.InvalidComponent;
                    const fields = switch (entry.value_ptr.*) {
                        .object => |fields| fields,
                        else => return error.InvalidField,
                    };
                    const json = try mergeFields(self.allocator, arena, spec, spec.defaults_json, fields);
                    errdefer self.allocator.free(json);
                    try record.components.put(self.allocator, spec.name, json);
                }
            }
            if (loaded.contains(id)) return error.InvalidJson;
            try loaded.put(self.allocator, id, record);
            highest = @max(highest, id);
        }

        for (self.entities.values()) |*record| self.freeRecord(record);
        self.entities.deinit(self.allocator);
        self.entities = loaded;
        self.next_entity = highest + 1;
        self.mutations += 1;
        try self.note("info", "load_scene \"{s}\": {d} entities", .{ path, self.entities.count() });
    }

    fn saveSceneFn(ctx: *anyopaque, path: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var allocating: std.Io.Writer.Allocating = .init(self.allocator);
        defer allocating.deinit();
        var json: Stringify = .{ .writer = &allocating.writer, .options = .{ .whitespace = .indent_2 } };
        self.writeScene(&json) catch return error.OutOfMemory;
        allocating.writer.writeByte('\n') catch return error.OutOfMemory;
        try self.ensureParentDir(path);
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = allocating.written() }) catch return error.IoFailed;
        try self.note("info", "save_scene \"{s}\": {d} entities", .{ path, self.entities.count() });
    }

    fn sceneJsonFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var allocating: std.Io.Writer.Allocating = .init(allocator);
        errdefer allocating.deinit();
        var json: Stringify = .{ .writer = &allocating.writer, .options = .{ .whitespace = .indent_2 } };
        self.writeScene(&json) catch return error.OutOfMemory;
        return allocating.toOwnedSlice() catch return error.OutOfMemory;
    }

    // ─── Several scenes: an in-memory list, no files ───────────────

    fn sceneIndex(self: *const StubOps, path: []const u8) ?usize {
        for (self.scenes[0..self.scene_count], 0..) |*scene, index| {
            if (std.mem.eql(u8, scene.path(), path)) return index;
        }
        return null;
    }

    fn loadedSceneCount(self: *const StubOps) usize {
        var total: usize = 0;
        for (self.scenes[0..self.scene_count]) |scene| total += @intFromBool(scene.loaded);
        return total;
    }

    fn loadSceneWithFn(ctx: *anyopaque, request: api.LoadSceneRequest) api.Error!void {
        if (request.mode == .replace) return loadSceneFn(ctx, request.path);
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const index = self.sceneIndex(request.path) orelse return error.NotFound;
        const scene = &self.scenes[index];
        switch (request.mode) {
            .replace => unreachable,
            .additive => scene.loaded = true,
            .unload => {
                if (!scene.loaded) return error.NotFound;
                if (self.loadedSceneCount() == 1) return error.InvalidField;
                scene.* = .{ .path_buffer = scene.path_buffer, .path_len = scene.path_len, .start = scene.start };
            },
        }
        self.mutations += 1;
        try self.note("info", "load_scene \"{s}\" ({s})", .{ request.path, @tagName(request.mode) });
    }

    fn listScenesFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.SceneInfo {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const out = try allocator.alloc(api.SceneInfo, self.scene_count);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |row| allocator.free(row.path);
            allocator.free(out);
        }
        for (self.scenes[0..self.scene_count], 0..) |*scene, index| {
            out[index] = .{
                .path = try allocator.dupe(u8, scene.path()),
                .loaded = scene.loaded,
                .base = scene.base,
                .active = scene.active,
                .start = scene.start,
                .entities = if (scene.base) @intCast(self.entities.count()) else 0,
            };
            filled += 1;
        }
        return out;
    }

    fn addScene(self: *StubOps, path: []const u8) api.Error!void {
        if (!std.mem.endsWith(u8, path, ".json") or path.len > 64) return error.InvalidField;
        if (self.sceneIndex(path) != null) return error.InvalidField;
        if (self.scene_count == stub_scene_capacity) return error.InvalidField;
        self.scenes[self.scene_count] = StubScene.init(path, false);
        self.scene_count += 1;
    }

    fn createSceneFn(ctx: *anyopaque, path: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.addScene(path);
        try self.note("info", "create_scene \"{s}\"", .{path});
    }

    fn duplicateSceneFn(ctx: *anyopaque, request: api.DuplicateSceneRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.sceneIndex(request.from) == null) return error.NotFound;
        try self.addScene(request.to);
        try self.note("info", "duplicate_scene \"{s}\" -> \"{s}\"", .{ request.from, request.to });
    }

    fn renameSceneFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.RenameSceneRequest) api.Error!api.RenameSceneResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.play_state != .stopped) return error.PlayInProgress;
        const index = self.sceneIndex(request.from) orelse return error.NotFound;
        if (!std.mem.endsWith(u8, request.to, ".json") or request.to.len > 64) return error.InvalidField;
        if (self.sceneIndex(request.to) != null) return error.InvalidField;
        self.scenes[index].setPath(request.to);
        const files = try allocator.alloc([]const u8, 1);
        errdefer allocator.free(files);
        files[0] = try allocator.dupe(u8, "project.json");
        errdefer allocator.free(files[0]);
        try self.note("info", "rename_scene \"{s}\" -> \"{s}\"", .{ request.from, request.to });
        return .{ .files = files, .references = 1, .mentions = &.{} };
    }

    fn deleteSceneFn(ctx: *anyopaque, request: api.DeleteSceneRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const index = self.sceneIndex(request.path) orelse return error.NotFound;
        if (self.scenes[index].loaded or self.scenes[index].start) return error.InvalidField;
        for (index..self.scene_count - 1) |cursor| self.scenes[cursor] = self.scenes[cursor + 1];
        self.scene_count -= 1;
        self.scenes[self.scene_count] = .{};
    }

    fn setStartSceneFn(ctx: *anyopaque, path: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const index = self.sceneIndex(path) orelse return error.NotFound;
        for (self.scenes[0..self.scene_count]) |*scene| scene.start = false;
        self.scenes[index].start = true;
    }

    fn setActiveSceneFn(ctx: *anyopaque, path: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const index = self.sceneIndex(path) orelse return error.NotFound;
        if (!self.scenes[index].loaded) return error.NotFound;
        for (self.scenes[0..self.scene_count]) |*scene| scene.active = false;
        self.scenes[index].active = true;
    }

    fn screenshotFn(ctx: *anyopaque, request: api.ScreenshotRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (request.width == 0 or request.height == 0) return error.InvalidField;
        // A saved camera view is looked up the way the Session looks it up, so
        // a client sees the same NotFound for a name nobody saved.
        if (request.bookmark) |key| {
            const parsed = @import("../project/manifest.zig").parse(self.allocator, self.settings_document orelse "{\"name\":\"Stub\"}") catch return error.InvalidField;
            defer parsed.deinit();
            const saved = @import("../project/editor_settings.zig").bookmarksOf(parsed.value.editor);
            if (saved.find(key) == null) return error.NotFound;
        }
        var png_buffer: [2048]u8 = undefined;
        var png_writer: std.Io.Writer = .fixed(&png_buffer);
        encodeStubPng(&png_writer) catch return error.RenderFailed;
        try self.ensureParentDir(request.path);
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = request.path, .data = png_writer.buffered() }) catch return error.IoFailed;
        // A view of the stub's picture has its first colour everywhere.
        if (request.view != .none) if (request.seen) |seen| {
            seen.* = .{ .view = request.view };
            for (0..png_width * png_height) |_| seen.count(0);
        };
        try self.note("info", "screenshot {d}x{d} ({s} camera) -> \"{s}\" (stub renders {d}x{d})", .{
            request.width, request.height, request.bookmark orelse @tagName(request.camera), request.path, png_width, png_height,
        });
    }

    /// `capture` without a GPU: a still is the stub's PNG, as `screenshot`
    /// writes it; a sequence needs a simulation the stub has none of.
    fn captureFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.CaptureRequest) api.Error!api.CaptureResult {
        const self = fromCtx(ctx);
        if (request.width == 0 or request.height == 0) return error.InvalidField;
        if (request.replay != null) {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.note("warning", "capture: the stub has no simulation to re-run a replay through", .{}) catch {};
            return error.NotSupported;
        }
        try screenshotFn(ctx, .{ .path = request.out, .width = request.width, .height = request.height, .camera = request.camera, .bookmark = request.bookmark, .allow_outside_project = request.allow_outside_project });
        const path = try allocator.dupe(u8, request.out);
        errdefer allocator.free(path);
        const video_path = try allocator.dupe(u8, "");
        return .{ .path = path, .frames = 1, .digests = &.{}, .diverged_frame = null, .expected_digest = null, .video = .not_asked, .video_path = video_path };
    }

    /// `play_sound` with no mixer behind it: the arguments are checked exactly
    /// as the engine checks them (an unknown bus is `InvalidField`, an empty
    /// clip too) and the call is noted, so a client can exercise the tool
    /// without a sound device or a project.
    fn playSoundFn(ctx: *anyopaque, request: api.PlaySoundRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (request.clip.len == 0) return error.InvalidField;
        var known = false;
        for (bus_names) |name| {
            if (std.mem.eql(u8, name, request.bus)) known = true;
        }
        if (!known) return error.InvalidField;
        try self.note("info", "play_sound \"{s}\" ({s} bus, volume {d}, pitch {d}, {s})", .{
            request.clip,
            request.bus,
            request.volume,
            request.pitch,
            if (request.position == null) "flat" else "spatial",
        });
    }

    /// `play_cue` with no project to read one from: every name is a cue.
    fn playCueFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.PlayCueRequest) api.Error![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (request.name.len == 0) return error.NotFound;
        try self.note("info", "play_cue \"{s}\"", .{request.name});
        return std.fmt.allocPrint(allocator, "{s}: nothing of it is in the stub's project.", .{request.name});
    }

    /// The stub keeps a tiny variable table of its own, so a client can drive
    /// `set_variable` / `get_variables` end to end without a project: the same
    /// refusals the engine makes (an unnamed variable, one nothing declared)
    /// and the same shape back.
    fn setVariableFn(ctx: *anyopaque, request: api.SetVariableRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (request.name.len == 0 or request.name.len >= stub_variable_name_len) return error.InvalidField;
        var found: ?*StubVariable = null;
        for (self.variables[0..self.variable_count]) |*row| {
            if (std.mem.eql(u8, row.name(), request.name)) found = row;
        }
        if (found == null) {
            if (!request.declare) return error.NotFound;
            if (self.variable_count == self.variables.len) return error.InvalidField;
            const row = &self.variables[self.variable_count];
            row.* = .{};
            @memcpy(row.name_buffer[0..request.name.len], request.name);
            row.name_len = @intCast(request.name.len);
            self.variable_count += 1;
            found = row;
        }
        const row = found.?;
        if (request.text) |text| {
            if (text.len >= row.text_buffer.len) return error.InvalidField;
            @memcpy(row.text_buffer[0..text.len], text);
            row.text_len = @intCast(text.len);
            row.kind = .text;
        } else if (request.flag) |flag| {
            row.flag = flag;
            row.kind = .flag;
        } else {
            const number = request.number orelse 0;
            if (!std.math.isFinite(number)) return error.InvalidField;
            row.number = if (request.add) row.number + number else number;
            row.kind = .number;
        }
        try self.note("info", "set_variable {s}", .{request.name});
    }

    /// `spawn_now`: the stub has no `Spawner`, so it says so rather than
    /// pretending to have made something.
    fn spawnNowFn(ctx: *anyopaque, entity: api.Entity) api.Error!api.Entity {
        const self = fromCtx(ctx);
        try self.note("warn", "spawn_now {d}: the stub has no components", .{entity});
        return error.InvalidComponent;
    }

    /// `set_bus_volume`: remembered, so `get_buses` reads back what was set.
    fn setBusVolumeFn(ctx: *anyopaque, request: api.SetBusVolumeRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!std.math.isFinite(request.volume) or request.volume < 0) return error.InvalidField;
        if (!self.buses.setVolume(request.bus, request.volume)) return error.NotFound;
        return;
    }

    // ─── Screens, the theme and the strings table (docs/UI.md) ──────────
    //
    // The stub keeps two screens and one string so a client can drive the whole
    // vocabulary — show, hide, list, measure, restyle, translate — with no
    // project and no GPU anywhere.

    const stub_screens = [_][]const u8{ "title", "pause" };

    fn screenIndex(name: []const u8) ?usize {
        for (stub_screens, 0..) |candidate, index| {
            if (std.mem.eql(u8, candidate, name)) return index;
        }
        return null;
    }

    fn showScreenFn(ctx: *anyopaque, request: api.ShowScreenRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const index = screenIndex(request.name) orelse return error.NotFound;
        self.shown_screens[index] = if (request.toggle) !self.shown_screens[index] else true;
    }

    fn hideScreenFn(ctx: *anyopaque, request: api.HideScreenRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (request.name.len == 0) {
            var index = self.shown_screens.len;
            while (index > 0) {
                index -= 1;
                if (!self.shown_screens[index]) continue;
                self.shown_screens[index] = false;
                return;
            }
            return error.NotFound;
        }
        const index = screenIndex(request.name) orelse return error.NotFound;
        if (!self.shown_screens[index]) return error.NotFound;
        self.shown_screens[index] = false;
    }

    fn getScreensFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.ScreenInfo {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var out = try allocator.alloc(api.ScreenInfo, stub_screens.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |row| {
                allocator.free(row.name);
                allocator.free(row.path);
                allocator.free(row.focus);
            }
            allocator.free(out);
        }
        for (stub_screens, 0..) |name, index| {
            out[index] = .{
                .name = try allocator.dupe(u8, name),
                .path = try std.fmt.allocPrint(allocator, "ui/{s}.json", .{name}),
                .shown = self.shown_screens[index],
                .show_on_start = index == 0,
                .pauses_world = true,
                .captures_input = true,
                .focus = try allocator.dupe(u8, if (self.shown_screens[index]) "PlayButton" else ""),
            };
            filled = index + 1;
        }
        return out;
    }

    fn screenLayoutFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.ScreenLayoutRequest) api.Error!api.ScreenLayout {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const name = if (request.screen.len != 0) request.screen else stub_screens[0];
        if (screenIndex(name) == null) return error.NotFound;
        const width: f32 = @floatFromInt(request.width);
        const height: f32 = @floatFromInt(request.height);
        var widgets = try allocator.alloc(api.ScreenWidget, 1);
        errdefer allocator.free(widgets);
        widgets[0] = .{
            .entity = 2,
            .kind = try allocator.dupe(u8, "Button"),
            .name = try allocator.dupe(u8, "PlayButton"),
            .x = @round(width / 2 - 130),
            .y = @round(height / 2 - 28),
            .w = 260,
            .h = 56,
            .text = try allocator.dupe(u8, "Play"),
            .fill = 0,
            .fill_w = 0,
            .focused = true,
            .focusable = true,
            .radius = 8,
        };
        return .{
            .screen = try allocator.dupe(u8, name),
            .width = request.width,
            .height = request.height,
            .widgets = widgets,
            .findings = try allocator.alloc(api.LayoutFinding, 0),
        };
    }

    /// Every screen, with nothing wrong with any of them.
    fn screenCheckFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.ScreenCheckRequest) api.Error!api.ScreenCheck {
        _ = ctx;
        if (request.screen.len != 0 and screenIndex(request.screen) == null) return error.NotFound;
        const count: usize = if (request.screen.len != 0) 1 else stub_screens.len;
        const screens = try allocator.alloc([]const u8, count);
        for (screens, 0..) |*screen, index| screen.* = try allocator.dupe(u8, if (request.screen.len != 0) request.screen else stub_screens[index]);
        const languages = try allocator.alloc([]const u8, 1);
        languages[0] = try allocator.dupe(u8, if (request.language.len != 0) request.language else "en");
        const sizes: []const [2]u32 = if (request.sizes.len != 0) request.sizes else &.{.{ 1920, 1080 }};
        return .{ .screens = screens, .languages = languages, .sizes = try allocator.dupe([2]u32, sizes) };
    }

    /// The engine's two faces and every bundled one, as a project with no
    /// fonts of its own answers.
    fn listFontsFn(_: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.FontEntry {
        const bundled = @import("../project/bundled_fonts.zig");
        var rows = try allocator.alloc(api.FontEntry, 2 + bundled.all.len);
        rows[0] = .{ .name = "sans", .path = "", .look = "", .kind = .engine };
        rows[1] = .{ .name = "mono", .path = "", .look = "", .kind = .engine };
        for (bundled.all, 2..) |font, index| rows[index] = .{ .name = font.name, .path = "", .look = font.look, .kind = .bundled };
        return rows;
    }

    fn getThemeFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        ui_theme.writeJson(&self.theme, &out.writer) catch return error.OutOfMemory;
        return out.toOwnedSlice() catch return error.OutOfMemory;
    }

    fn getWindowSettingsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        std.json.Stringify.value(self.window_settings, .{}, &writer.writer) catch return error.OutOfMemory;
        return writer.toOwnedSlice();
    }

    fn setWindowSettingsFn(ctx: *anyopaque, json: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidField,
        };
        defer parsed.deinit();
        var next = self.window_settings.overlay(parsed.value) catch return error.InvalidField;
        var title: [256]u8 = @splat(0);
        @memcpy(title[0..next.title.len], next.title);
        self.window_title = title;
        next.title = self.window_title[0..next.title.len];
        self.window_settings = next;
        self.mutations += 1;
    }

    fn getPhysicsSettingsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const parsed = @import("../project/manifest.zig").parse(allocator, self.settings_document orelse "{\"name\":\"Stub\"}") catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        defer parsed.deinit();
        const value = parsed.value.physicsSettings() catch return error.InvalidField;
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        std.json.Stringify.value(value, .{}, &writer.writer) catch return error.OutOfMemory;
        return writer.toOwnedSlice();
    }

    fn getRenderingSettingsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const parsed = @import("../project/manifest.zig").parse(allocator, self.settings_document orelse "{\"name\":\"Stub\"}") catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        defer parsed.deinit();
        const value: @import("../project/rendering_settings.zig").Settings = parsed.value.rendering orelse .{};
        return value.resolved().json(allocator);
    }

    fn setRenderingSettingsFn(ctx: *anyopaque, json: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const patch = @import("../project/rendering_settings.zig").manifestPatch(self.allocator, json) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        defer self.allocator.free(patch);
        const candidate = @import("../project/json_patch.zig").mergeBytes(self.allocator, self.settings_document orelse "{\"name\":\"Stub\"}", patch) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        errdefer self.allocator.free(candidate);
        const parsed = @import("../project/manifest.zig").parse(self.allocator, candidate) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        parsed.deinit();
        if (self.settings_document) |previous| self.allocator.free(previous);
        self.settings_document = candidate;
        self.mutations += 1;
    }

    fn getMetadataSettingsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const parsed = @import("../project/manifest.zig").parse(allocator, self.settings_document orelse "{\"name\":\"Stub\"}") catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        defer parsed.deinit();
        const value = parsed.value.metadataSettings() catch return error.InvalidField;
        return value.json(allocator);
    }

    fn setMetadataSettingsFn(ctx: *anyopaque, json: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const patch = @import("../project/metadata_settings.zig").manifestPatch(self.allocator, json) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        defer self.allocator.free(patch);
        const candidate = @import("../project/json_patch.zig").mergeBytes(self.allocator, self.settings_document orelse "{\"name\":\"Stub\"}", patch) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        errdefer self.allocator.free(candidate);
        const parsed = @import("../project/manifest.zig").parse(self.allocator, candidate) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        parsed.deinit();
        if (self.settings_document) |previous| self.allocator.free(previous);
        self.settings_document = candidate;
        self.mutations += 1;
    }

    /// The stub's environment world: one directional `Sun`, no Environment
    /// until a client sets one.
    fn environmentScene(self: *StubOps) api.Error!*EnvironmentScene {
        if (self.environment_scene) |scene| return scene;
        const scene = try self.allocator.create(EnvironmentScene);
        errdefer self.allocator.destroy(scene);
        scene.* = .{ .world = World.init(self.allocator), .registry = ComponentRegistry.init(self.allocator) };
        errdefer {
            scene.world.deinit();
            scene.registry.deinit();
        }
        const components = @import("../components/mod.zig");
        components.registerBuiltins(&scene.registry) catch return error.OutOfMemory;
        const sun = scene.world.createNamedEntity("Sun") catch return error.OutOfMemory;
        scene.world.setComponent(sun, @import("../math/transform.zig").Transform, .{}) catch return error.OutOfMemory;
        scene.world.setComponent(sun, components.LightComponent, .{ .kind = .directional }) catch return error.OutOfMemory;
        self.environment_scene = scene;
        return scene;
    }

    fn getEnvironmentFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const scene = try self.environmentScene();
        return environment_ops.describe(allocator, &scene.world, &scene.registry);
    }

    fn setEnvironmentFn(ctx: *anyopaque, json: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const scene = try self.environmentScene();
        _ = try environment_ops.apply(self.allocator, &scene.world, &scene.registry, json);
        self.mutations += 1;
        try self.note("info", "set_environment", .{});
    }

    /// `get_art_style`: the engine's own description, with the stub's choice.
    fn getArtStyleFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return @import("../project/art_styles.zig").describe(allocator, self.art_style);
    }

    /// `edit_trail`: the stub has no person editing beside it, so its trail
    /// is always empty.
    fn editTrailFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.EditTrailRequest) api.Error![]u8 {
        _ = ctx;
        _ = request;
        return allocator.dupe(u8, "{\"latest\":0,\"told_through\":0,\"compacted\":0,\"entries\":[]}") catch error.OutOfMemory;
    }

    /// `set_art_style`: the name checked as the real op checks it; the stub
    /// has no project to dress, so the answer says nothing changed on disk.
    fn setArtStyleFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.SetArtStyleRequest) api.Error![]u8 {
        const art_styles = @import("../project/art_styles.zig");
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const choice = art_styles.Choice.parse(request.style) orelse {
            try self.note("warning", "set_art_style: no style called {s}", .{request.style});
            return error.InvalidField;
        };
        self.art_style = switch (choice) {
            .none => null,
            .style => |style| style,
        };
        self.mutations += 1;
        try self.note("info", "set_art_style {s}", .{choice.name()});
        return std.fmt.allocPrint(allocator, "{{\"style\":\"{s}\",\"changed\":false,\"checkpoint\":null}}", .{choice.name()});
    }

    fn getSnapSettingsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const parsed = @import("../project/manifest.zig").parse(allocator, self.settings_document orelse "{\"name\":\"Stub\"}") catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        defer parsed.deinit();
        return @import("../project/editor_settings.zig").snapOf(parsed.value.editor).json(allocator);
    }

    fn setSnapSettingsFn(ctx: *anyopaque, json: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const patch = @import("../project/editor_settings.zig").snapPatch(self.allocator, json) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        defer self.allocator.free(patch);
        const candidate = @import("../project/json_patch.zig").mergeBytes(self.allocator, self.settings_document orelse "{\"name\":\"Stub\"}", patch) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        errdefer self.allocator.free(candidate);
        const parsed = @import("../project/manifest.zig").parse(self.allocator, candidate) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        parsed.deinit();
        if (self.settings_document) |previous| self.allocator.free(previous);
        self.settings_document = candidate;
        self.mutations += 1;
    }

    fn listCameraBookmarksFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const parsed = @import("../project/manifest.zig").parse(allocator, self.settings_document orelse "{\"name\":\"Stub\"}") catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        defer parsed.deinit();
        const editor_settings = @import("../project/editor_settings.zig");
        const list = editor_settings.bookmarksOf(parsed.value.editor);
        return editor_settings.listJson(allocator, list.slice());
    }

    fn setCameraBookmarkFn(ctx: *anyopaque, json: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        return self.editCameraBookmarks(.{ .set = json });
    }

    fn deleteCameraBookmarkFn(ctx: *anyopaque, key: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        return self.editCameraBookmarks(.{ .delete = key });
    }

    /// The stub's half of `Session.opSetCameraBookmark` / `opDeleteCameraBookmark`:
    /// the same model over the in-memory settings document.
    fn editCameraBookmarks(self: *StubOps, edit: union(enum) { set: []const u8, delete: []const u8 }) api.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const editor_settings = @import("../project/editor_settings.zig");
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const parsed = @import("../project/manifest.zig").parse(scratch, self.settings_document orelse "{\"name\":\"Stub\"}") catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        const current = editor_settings.bookmarksOf(parsed.value.editor);
        const next = switch (edit) {
            .set => |json| editor_settings.setBookmark(scratch, current, json),
            .delete => |key| editor_settings.deleteBookmark(current, key),
        } catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.NoSuchBookmark => error.NotFound,
            else => error.InvalidField,
        };
        const patch = try editor_settings.camerasPatch(scratch, next.slice());
        const candidate = @import("../project/json_patch.zig").mergeBytes(self.allocator, self.settings_document orelse "{\"name\":\"Stub\"}", patch) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        if (self.settings_document) |previous| self.allocator.free(previous);
        self.settings_document = candidate;
        self.mutations += 1;
    }

    /// The tag a stub entity carries, from its `Tag` fields JSON, or null.
    fn recordTag(scratch: std.mem.Allocator, record: *const Record) ?[]const u8 {
        const fields = record.components.get("Tag") orelse return null;
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, fields, .{}) catch return null;
        if (parsed != .object) return null;
        const value = parsed.object.get("value") orelse return null;
        if (value != .string or value.string.len == 0) return null;
        return value.string;
    }

    /// The stub's `Session.opListTagColors`: the same model over the stub's
    /// entities and its in-memory settings document.
    fn listTagColorsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.TagColor {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const tag_colors = @import("../project/tag_colors.zig");
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const parsed = @import("../project/manifest.zig").parse(scratch, self.settings_document orelse "{\"name\":\"Stub\"}") catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        const editor = parsed.value.editor;
        var counts: std.StringArrayHashMapUnmanaged(u32) = .empty;
        for (self.entities.values()) |*record| {
            const tag = recordTag(scratch, record) orelse continue;
            const slot = try counts.getOrPut(scratch, tag);
            if (!slot.found_existing) slot.value_ptr.* = 0;
            slot.value_ptr.* += 1;
        }
        if (tag_colors.table(editor)) |colors| {
            for (colors.keys()) |tag| {
                if (!tag_colors.validTag(tag)) continue;
                const slot = try counts.getOrPut(scratch, tag);
                if (!slot.found_existing) slot.value_ptr.* = 0;
            }
        }
        const Order = struct {
            keys: []const []const u8,
            pub fn lessThan(order: @This(), left: usize, right: usize) bool {
                return std.mem.lessThan(u8, order.keys[left], order.keys[right]);
            }
        };
        counts.sort(Order{ .keys = counts.keys() });
        const rows = try allocator.alloc(api.TagColor, counts.count());
        var filled: usize = 0;
        errdefer {
            for (rows[0..filled]) |row| {
                allocator.free(row.tag);
                allocator.free(row.color);
                allocator.free(row.hex);
            }
            allocator.free(rows);
        }
        for (counts.keys(), counts.values()) |tag, count| {
            const resolved = tag_colors.resolve(editor, tag);
            var hex_buffer: [7]u8 = undefined;
            const owned_tag = try allocator.dupe(u8, tag);
            errdefer allocator.free(owned_tag);
            const color = try allocator.dupe(u8, resolved.color);
            errdefer allocator.free(color);
            const hex = try allocator.dupe(u8, resolved.rgb.hex(&hex_buffer));
            rows[filled] = .{ .tag = owned_tag, .color = color, .hex = hex, .saved = resolved.saved, .entities = count };
            filled += 1;
        }
        return rows;
    }

    fn setTagColorFn(ctx: *anyopaque, request: api.TagColorRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const parsed = @import("../project/manifest.zig").parse(scratch, self.settings_document orelse "{\"name\":\"Stub\"}") catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        const patch = @import("../project/tag_colors.zig").setPatch(scratch, parsed.value.editor, request.tag, request.color) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        const candidate = @import("../project/json_patch.zig").mergeBytes(self.allocator, self.settings_document orelse "{\"name\":\"Stub\"}", patch) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        if (self.settings_document) |previous| self.allocator.free(previous);
        self.settings_document = candidate;
        self.mutations += 1;
    }

    fn getAudioSettingsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const parsed = @import("../project/manifest.zig").parse(allocator, self.settings_document orelse "{\"name\":\"Stub\"}") catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        defer parsed.deinit();
        return @import("../audio/buses.zig").settingsJson(allocator, parsed.value.audio orelse .{}) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
    }

    fn setPhysicsSettingsFn(ctx: *anyopaque, json: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.play_state != .stopped) return error.PlayInProgress;
        const patch = @import("../project/physics_settings.zig").manifestPatch(self.allocator, json) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        defer self.allocator.free(patch);
        const candidate = @import("../project/json_patch.zig").mergeBytes(self.allocator, self.settings_document orelse "{\"name\":\"Stub\"}", patch) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        errdefer self.allocator.free(candidate);
        const parsed = @import("../project/manifest.zig").parse(self.allocator, candidate) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        parsed.deinit();
        if (self.settings_document) |previous| self.allocator.free(previous);
        self.settings_document = candidate;
        self.mutations += 1;
    }

    fn setAudioSettingsFn(ctx: *anyopaque, json: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.play_state != .stopped) return error.PlayInProgress;
        const patch = @import("../project/audio_settings.zig").manifestPatch(self.allocator, json) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        defer self.allocator.free(patch);
        const candidate = @import("../project/json_patch.zig").mergeBytes(self.allocator, self.settings_document orelse "{\"name\":\"Stub\"}", patch) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        errdefer self.allocator.free(candidate);
        const parsed = @import("../project/manifest.zig").parse(self.allocator, candidate) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidField,
        };
        parsed.deinit();
        if (self.settings_document) |previous| self.allocator.free(previous);
        self.settings_document = candidate;
        self.mutations += 1;
    }

    fn setThemeFn(ctx: *anyopaque, request: api.SetThemeRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (request.preset) |name| {
            const preset = ui_theme.preset(name) orelse return error.InvalidField;
            self.theme = ui_theme.fromJson(preset.json) catch return error.OutOfMemory;
        }
        if (request.json) |object| {
            self.theme = ui_theme.overlay(self.theme, object) catch return error.InvalidField;
        }
    }

    fn getStringsFn(ctx: *anyopaque, allocator: std.mem.Allocator, _: []const u8) api.Error![]api.StringEntry {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const rows = self.strings.rows();
        var out = try allocator.alloc(api.StringEntry, rows.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |row| {
                allocator.free(row.key);
                allocator.free(row.value);
            }
            allocator.free(out);
        }
        for (rows, 0..) |row, index| {
            out[index] = .{
                .key = try allocator.dupe(u8, row.key),
                .value = try allocator.dupe(u8, row.value),
            };
            filled = index + 1;
        }
        return out;
    }

    fn setStringFn(ctx: *anyopaque, request: api.SetStringRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (request.key.len == 0) return error.InvalidField;
        if (request.remove) {
            _ = self.strings.remove(request.key);
            return;
        }
        self.strings.set(request.key, request.value) catch return error.OutOfMemory;
    }

    /// `get_buses`: the built-in mixer, with `master` first.
    fn getBusesFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.BusVolume {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const list = self.buses.all();
        var out = try allocator.alloc(api.BusVolume, list.len + 1);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |row| allocator.free(row.name);
            allocator.free(out);
        }
        out[0] = .{ .name = try allocator.dupe(u8, audio_buses.master_name), .volume = self.buses.master };
        filled = 1;
        for (list, 0..) |bus, index| {
            out[index + 1] = .{ .name = try allocator.dupe(u8, bus.getName()), .volume = bus.volume };
            filled = index + 2;
        }
        return out;
    }

    /// `get_input_map`: the engine's default actions, so an MCP client can be
    /// exercised against the real vocabulary without a project.
    fn getInputMapFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.InputAction {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const map = action_map.builtin_map;
        var out = try allocator.alloc(api.InputAction, map.count);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |row| freeStubInputAction(allocator, row);
            allocator.free(out);
        }
        for (map.slice(), 0..) |*action, index| {
            out[index] = .{
                .name = try allocator.dupe(u8, action.getName()),
                .kind = switch (action.kind) {
                    .digital => .digital,
                    .axis => .axis,
                },
                .keys = try stubBindings(allocator, action, .key, 1),
                .negative_keys = try stubBindings(allocator, action, .key, -1),
                .mouse = try stubBindings(allocator, action, .mouse, 1),
                .buttons = try stubBindings(allocator, action, .button, 1),
                .negative_buttons = try stubBindings(allocator, action, .button, -1),
                .axes = try stubBindings(allocator, action, .axis, 1),
                .dead_zone = action.dead_zone,
                .invert = action.invert,
                .scale = action.scale,
                .description = try allocator.dupe(u8, action.getDescription()),
                .value = 0,
            };
            filled = index + 1;
        }
        return out;
    }

    fn stubBindings(
        allocator: std.mem.Allocator,
        action: *const action_map.Action,
        source: action_map.Source,
        sign: i8,
    ) std.mem.Allocator.Error![][]const u8 {
        var count: usize = 0;
        for (action.slice()) |binding| {
            if (binding.source == source and (source == .axis or binding.sign == sign)) count += 1;
        }
        var out = try allocator.alloc([]const u8, count);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |name| allocator.free(name);
            allocator.free(out);
        }
        for (action.slice()) |binding| {
            if (binding.source != source) continue;
            if (source != .axis and binding.sign != sign) continue;
            out[filled] = try allocator.dupe(u8, binding.getName());
            filled += 1;
        }
        return out;
    }

    fn freeStubInputAction(allocator: std.mem.Allocator, row: api.InputAction) void {
        allocator.free(row.name);
        allocator.free(row.description);
        for ([_][]const []const u8{ row.keys, row.negative_keys, row.mouse, row.buttons, row.negative_buttons, row.axes }) |list| {
            for (list) |name| allocator.free(name);
            allocator.free(list);
        }
    }

    /// `set_input_map`: the stub has no `project.json` to write, so it accepts
    /// a well-formed request and changes nothing (and refuses an empty name,
    /// which is the check a client should see fail).
    fn setInputMapFn(ctx: *anyopaque, request: api.SetInputMapRequest) api.Error!void {
        _ = ctx;
        // A setting alone is a whole request (`input.haptics`, `input.local_players`).
        if (request.action.len == 0 and request.haptics == null and request.local_players == null and
            request.join_screen == null and request.join_minimum == null and request.keyboard_hands == null and
            request.hand_names == null and request.join_actions == null and request.controls == null and request.context == null) return error.InvalidField;
        return;
    }

    /// The stub's saves live in memory: one slot at a time is enough to drive a
    /// client through save → list → load → delete.
    fn saveGameFn(ctx: *anyopaque, request: api.SaveGameRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (request.slot.len == 0 or request.slot.len > self.save_slot.len) return error.InvalidField;
        for (request.slot) |byte| {
            const ok = std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '-' or byte == '_';
            if (!ok) return error.InvalidField;
        }
        @memcpy(self.save_slot[0..request.slot.len], request.slot);
        self.save_slot_len = @intCast(request.slot.len);
        return;
    }

    fn loadGameFn(ctx: *anyopaque, slot: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!std.mem.eql(u8, self.save_slot[0..self.save_slot_len], slot)) return error.NotFound;
        return;
    }

    fn listSavesFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.SaveSummary {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.save_slot_len == 0) return allocator.alloc(api.SaveSummary, 0);
        var out = try allocator.alloc(api.SaveSummary, 1);
        errdefer allocator.free(out);
        out[0] = .{
            .slot = try allocator.dupe(u8, self.save_slot[0..self.save_slot_len]),
            .scene = try allocator.dupe(u8, "scenes/main.json"),
            .playtime = 0,
            .entities = 0,
            .variables = @intCast(self.variable_count),
            .bytes = 0,
            .written_at = 0,
            .reason = try allocator.dupe(u8, ""),
        };
        return out;
    }

    /// `get_progress`: the stub's game has no levels and its player nothing
    /// earned.
    fn getProgressFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        _ = fromCtx(ctx);
        return allocator.dupe(u8, "{\"file\":\"\",\"levels\":[],\"current\":null,\"level_time\":0,\"finished\":false,\"volume\":{},\"fullscreen\":null,\"render_scale\":null,\"frame_rate\":null}");
    }

    /// `reset_progress`: nothing to forget.
    fn resetProgressFn(ctx: *anyopaque) api.Error!void {
        _ = fromCtx(ctx);
    }

    /// `start_level`: the stub has no Levels list.
    fn startLevelFn(ctx: *anyopaque, level: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.note("warn", "start_level {s}: the stub's game has no Levels list", .{level}) catch {};
        return error.NotFound;
    }

    fn deleteSaveFn(ctx: *anyopaque, slot: []const u8) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!std.mem.eql(u8, self.save_slot[0..self.save_slot_len], slot)) return error.NotFound;
        self.save_slot_len = 0;
        return;
    }

    fn getVariablesFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.VariableValue {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var out = try allocator.alloc(api.VariableValue, self.variable_count);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |row| {
                allocator.free(row.name);
                allocator.free(row.text);
                allocator.free(row.description);
            }
            allocator.free(out);
        }
        for (self.variables[0..self.variable_count], 0..) |*row, index| {
            out[index] = .{
                .name = try allocator.dupe(u8, row.name()),
                .kind = @tagName(row.kind),
                .number = row.number,
                .text = try allocator.dupe(u8, row.text()),
                .flag = row.flag,
                .description = try allocator.dupe(u8, ""),
            };
            filled = index + 1;
        }
        return out;
    }

    /// The stub has no project on disk, so an import is answered with what it
    /// WOULD have done: the path the file would take, and no entity. Enough for
    /// a client to exercise the tool's shape without a folder to write into.
    fn importAssetFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.ImportAssetRequest) api.Error!api.ImportResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (request.source_path.len == 0) return error.InvalidField;
        const kind: api.AssetKind = switch (request.kind) {
            .auto => stubKindOf(request.source_path) orelse return error.InvalidField,
            .texture => .texture,
            .model => .model,
            .sound => .sound,
            .font => .font,
            .hdri => .hdri,
        };
        try self.note("info", "import_asset \"{s}\" as {s}", .{ request.source_path, @tagName(kind) });
        const asset_path = try std.fmt.allocPrint(allocator, "assets/{s}/{s}", .{ stubDirectoryOf(kind), std.fs.path.basename(request.source_path) });
        errdefer allocator.free(asset_path);
        const warning = try allocator.dupe(u8, "the stub server has no project on disk; nothing was copied");
        errdefer allocator.free(warning);
        const warnings = try allocator.alloc([]const u8, 1);
        warnings[0] = warning;
        return .{
            .asset_path = asset_path,
            .kind = kind,
            .entity = null,
            .entity_name = try allocator.dupe(u8, ""),
            .deduplicated = false,
            .warnings = warnings,
        };
    }

    fn stubKindOf(path: []const u8) ?api.AssetKind {
        const table = [_]struct { ext: []const u8, kind: api.AssetKind }{
            .{ .ext = ".png", .kind = .texture },
            .{ .ext = ".jpg", .kind = .texture },
            .{ .ext = ".jpeg", .kind = .texture },
            .{ .ext = ".glb", .kind = .model },
            .{ .ext = ".gltf", .kind = .model },
            .{ .ext = ".fbx", .kind = .model },
            .{ .ext = ".obj", .kind = .model },
            .{ .ext = ".wav", .kind = .sound },
            .{ .ext = ".ogg", .kind = .sound },
            .{ .ext = ".ttf", .kind = .font },
            .{ .ext = ".otf", .kind = .font },
            .{ .ext = ".hdr", .kind = .hdri },
        };
        const ext = std.fs.path.extension(path);
        for (table) |row| {
            if (std.ascii.eqlIgnoreCase(ext, row.ext)) return row.kind;
        }
        return null;
    }

    fn stubDirectoryOf(kind: api.AssetKind) []const u8 {
        return switch (kind) {
            .texture => "textures",
            .model => "models",
            .sound => "sounds",
            .font => "fonts",
            .material => "materials",
            .other => "other",
            .hdri => "skies",
        };
    }

    /// The stub keeps no files, so the list is empty — a true answer, like
    /// `list_snapshots`.
    fn listAssetsFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.AssetSummary {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.note("info", "list_assets (the stub keeps no files)", .{});
        return allocator.alloc(api.AssetSummary, 0);
    }

    fn removeAssetFn(ctx: *anyopaque, request: api.RemoveAssetRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.note("warning", "remove_asset \"{s}\": the stub keeps no files", .{request.path});
        return error.NotFound;
    }

    /// No project on disk: a kit import is answered as a refusal that says
    /// so, in the shape the real one answers in.
    fn importAssetsFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.ImportAssetsRequest) api.Error!api.ImportAssetsResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.note("info", "import_assets of {d} source(s): the stub keeps no files", .{request.sources.len});
        return .{ .arena = try api.newArena(allocator), .refused = "the stub server has no project on disk; nothing was copied" };
    }

    /// The stub never reaches the network.
    fn fetchAssetFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.FetchAssetRequest) api.Error!api.ImportAssetsResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.note("info", "fetch_asset \"{s}\": the stub downloads nothing", .{request.url});
        return .{ .arena = try api.newArena(allocator), .refused = "the stub server downloads nothing and has no project on disk" };
    }

    fn creditAssetFn(ctx: *anyopaque, request: api.CreditAssetRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.note("warning", "credit_asset \"{s}\": the stub keeps no files", .{request.path});
        return error.NotFound;
    }

    fn makeSoundFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.MakeSoundRequest) api.Error!api.MadeAudio {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.note("info", "make_sound \"{s}\": the stub makes no files", .{request.preset});
        return .{ .arena = try api.newArena(allocator), .refused = "the stub server has no project on disk to write a sound into" };
    }

    fn makeMusicFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.MakeMusicRequest) api.Error!api.MadeAudio {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.note("info", "make_music \"{s}\": the stub makes no files", .{request.mood});
        return .{ .arena = try api.newArena(allocator), .refused = "the stub server has no project on disk to write a track into" };
    }

    fn setPlayStateFn(ctx: *anyopaque, state: api.PlayState) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.play_state = state;
        try self.note("info", "play state -> {s}", .{@tagName(state)});
    }

    fn getPlayStateFn(ctx: *anyopaque) api.PlayState {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.play_state;
    }

    fn stepFn(ctx: *anyopaque, frames: u32) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // The frame counter is what makes an event trace readable, so even the
        // stub keeps one honest.
        self.frame += frames;
        try self.note("info", "step {d} frame(s) while {s}", .{ frames, @tagName(self.play_state) });
    }

    fn setTimeControlsFn(ctx: *anyopaque, request: api.TimeControlsRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (request.scale) |scale| {
            if (!std.math.isFinite(scale) or scale < api.min_time_scale or scale > api.max_time_scale) return error.InvalidField;
            self.time_scale = scale;
        }
        if (request.pause_on_error) |on| self.pause_on_error = on;
        try self.note("info", "time controls: {d}x, pause on error {s}", .{ self.time_scale, if (self.pause_on_error) "on" else "off" });
    }

    fn playFromHereFn(ctx: *anyopaque, request: api.PlayFromHereRequest) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // No editor camera and no saved views in the stub: only an explicit
        // view can be played from.
        if (request.pose == null) return error.NotSupported;
        self.play_state = .playing;
        self.frame = 0;
        try self.note("info", "play from here", .{});
    }

    fn restartFromCheckpointFn(ctx: *anyopaque) api.Error!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.note("warn", "restart_from_checkpoint: the stub has no git history", .{});
        return error.NotSupported;
    }

    fn logsFn(ctx: *anyopaque, allocator: std.mem.Allocator, max: u32) api.Error![]api.LogLine {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const count = @min(@as(usize, max), self.log_lines.items.len);
        const recent = self.log_lines.items[self.log_lines.items.len - count ..];
        const lines = try allocator.alloc(api.LogLine, count);
        for (recent, lines) |source, *line| {
            line.* = .{
                .level = try allocator.dupe(u8, source.level),
                .scope = try allocator.dupe(u8, "stub"),
                .text = try allocator.dupe(u8, source.text),
            };
        }
        return lines;
    }

    fn checkFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.CheckResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const diagnostics = try allocator.alloc(api.Diagnostic, 1);
        diagnostics[0] = .{
            .severity = .info,
            .message = try std.fmt.allocPrint(allocator, "stub: no project on disk to validate; {d} entities in memory", .{self.entities.count()}),
        };
        return .{ .ok = true, .diagnostics = diagnostics };
    }

    fn checkpointFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.CheckpointRequest) api.Error!api.CheckpointResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.mutations == 0) return .{ .commit = try allocator.dupe(u8, ""), .files_changed = 0 };
        self.checkpoints += 1;
        var hasher = std.crypto.hash.Sha1.init(.{});
        hasher.update(request.summary);
        hasher.update(std.mem.asBytes(&self.checkpoints));
        var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
        hasher.final(&digest);
        const hex = std.fmt.bytesToHex(digest, .lower);
        const result: api.CheckpointResult = .{
            .commit = try allocator.dupe(u8, &hex),
            .files_changed = self.mutations,
        };
        self.mutations = 0;
        try self.note("info", "checkpoint \"{s}\" -> {s}", .{ request.summary, hex[0..7] });
        return result;
    }

    // ─── Keep what you tuned while playing ───────────────────────────────────
    //
    // Nobody tunes anything in the stub — the list is filled by the EDITOR's
    // drawer and gizmo, and the stub has neither — so it is always empty, and
    // Keep answers "nothing to keep" (or `PlayInProgress` while playing),
    // which is exactly what a `zigame mcp` session with no editor answers.

    fn listPlayChangesFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.PlayChangeList {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{
            .playing = self.play_state != .stopped,
            .overflowed = false,
            .changes = try allocator.alloc(api.PlayChange, 0),
        };
    }

    fn keepPlayChangesFn(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.KeptPlayChanges {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.play_state != .stopped) return error.PlayInProgress;
        const summary = try allocator.dupe(u8, "Kept 0 play-mode changes");
        errdefer allocator.free(summary);
        return .{
            .kept = 0,
            .skipped = 0,
            .summary = summary,
            .commit = try allocator.dupe(u8, ""),
            .files_changed = 0,
        };
    }

    /// The stub pretends every platform is pinned and writes nothing: the
    /// workflow itself is `package/workflow.zig`'s, tested there and through a
    /// real Session (`publish_workflow_tool_tests.zig`).
    fn writePublishWorkflowFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.PublishWorkflowRequest) api.Error!api.PublishWorkflowResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.play_state != .stopped) return error.PlayInProgress;
        const all = [_][]const u8{ "windows-x86_64", "linux-x86_64", "macos-aarch64" };
        const targets = try allocator.dupe([]const u8, if (request.targets.len > 0) request.targets else &all);
        errdefer allocator.free(targets);
        const path = try allocator.dupe(u8, ".github/workflows/zigame-publish.yml");
        errdefer allocator.free(path);
        self.mutations += 1;
        try self.note("info", "write_publish_workflow", .{});
        return .{
            .path = path,
            .targets = targets,
            .skipped = try allocator.alloc([]const u8, 0),
            .created = true,
            .commit = try allocator.dupe(u8, ""),
            .files_changed = 0,
        };
    }

    /// The stub has no project on disk, so there is no guide to write: the
    /// answer a read-only (packaged) project gives. The real op is
    /// `Project.writeAgentFilesReport`, tested there and through a real Session.
    fn writeAgentFilesFn(ctx: *anyopaque) api.Error!api.AgentFilesResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.note("info", "write_agent_files: no project on disk", .{});
        return error.NotSupported;
    }

    /// The stub has no project on disk, so no `src/` to build: the answer a
    /// project without native code gets. The real op is `native_ops.zig`,
    /// tested through a real Session.
    fn buildNativeFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.NativeBuildRequest) api.Error!api.NativeBuildResult {
        _ = request;
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.note("info", "build_native: no project on disk", .{});
        return @import("../ops/native_ops.zig").absent(allocator);
    }

    /// The stub has no project and no machine to look on: Blender is never
    /// found, and every Blender tool answers the refusal a session without
    /// one answers (`blender_ops.not_set_up_sentence`). The real ops are
    /// `ops/blender_ops.zig` and `ops/art_ops.zig`, tested through a Session.
    fn blenderStatusFn(ctx: *anyopaque, allocator: std.mem.Allocator, _: api.BlenderStatusRequest) api.Error!api.BlenderStatus {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.note("info", "blender_status: no project on disk", .{});
        return .{ .arena = try api.newArena(allocator), .problem = @import("../ops/blender_ops.zig").not_set_up_sentence };
    }

    fn setupBlenderFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.BlenderSetupRequest) api.Error!api.BlenderSetupResult {
        _ = request;
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{ .arena = try api.newArena(allocator), .refused = "the stub has no machine to install Blender on" };
    }

    fn blenderRunFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.BlenderRunRequest) api.Error!api.BlenderRunResult {
        _ = request;
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{ .arena = try api.newArena(allocator), .refused = @import("../ops/blender_ops.zig").not_set_up_sentence };
    }

    fn blenderRenderFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.BlenderRenderRequest) api.Error!api.BlenderRenderResult {
        _ = request;
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{ .arena = try api.newArena(allocator), .refused = @import("../ops/blender_ops.zig").not_set_up_sentence };
    }

    fn blenderExportFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.BlenderExportRequest) api.Error!api.BlenderExportResult {
        _ = request;
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{ .arena = try api.newArena(allocator), .refused = @import("../ops/blender_ops.zig").not_set_up_sentence };
    }

    /// The real answer: it needs no Session and no Blender.
    fn blenderStagesFn(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.BlenderStagesRequest) api.Error!api.BlenderStagesResult {
        _ = ctx;
        return @import("../ops/blender_ops.zig").blenderStages(allocator, request);
    }

    fn artCheckFn(ctx: *anyopaque, allocator: std.mem.Allocator, kind: api.ArtCheckKind, request: api.ArtCheckRequest) api.Error!api.ArtCheckResult {
        _ = request;
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{ .arena = try api.newArena(allocator), .kind = kind, .refused = @import("../ops/blender_ops.zig").not_set_up_sentence };
    }

    fn discardPlayChangesFn(ctx: *anyopaque) api.Error!u32 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return 0;
    }

    fn howToFn(_: *anyopaque, allocator: std.mem.Allocator, request: api.HowToRequest) api.Error![]const u8 {
        return std.fmt.allocPrint(allocator, "asked: {s}{s}\n", .{ request.about, if (request.detail) " (detail)" else "" });
    }

    fn schemaFn(ctx: *anyopaque, allocator: std.mem.Allocator, component: ?[]const u8) api.Error![]const u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var allocating: std.Io.Writer.Allocating = .init(allocator);
        errdefer allocating.deinit();
        var json: Stringify = .{ .writer = &allocating.writer };
        if (component) |name| {
            const spec = findSpec(name) orelse return error.InvalidComponent;
            writeComponentSchema(spec, &json) catch return error.OutOfMemory;
        } else {
            writeSceneSchema(&json) catch return error.OutOfMemory;
        }
        return allocating.toOwnedSlice();
    }

    fn writeComponentSchema(spec: ComponentSpec, json: *Stringify) Stringify.Error!void {
        try json.beginObject();
        try json.objectField("$schema");
        try json.write("https://json-schema.org/draft/2020-12/schema");
        try json.objectField("title");
        try json.write(spec.name);
        try json.objectField("type");
        try json.write("object");
        try json.objectField("properties");
        try json.print("{s}", .{spec.properties_json});
        try json.objectField("additionalProperties");
        try json.write(false);
        try json.endObject();
    }

    fn writeSceneSchema(json: *Stringify) Stringify.Error!void {
        try json.beginObject();
        try json.objectField("$schema");
        try json.write("https://json-schema.org/draft/2020-12/schema");
        try json.objectField("title");
        try json.write("zigame scene (stub)");
        try json.objectField("type");
        try json.write("object");
        try json.objectField("required");
        try json.write(&[_][]const u8{"entities"});
        try json.objectField("properties");
        try json.beginObject();
        try json.objectField("entities");
        try json.beginObject();
        try json.objectField("type");
        try json.write("array");
        try json.objectField("items");
        try json.beginObject();
        try json.objectField("type");
        try json.write("object");
        try json.objectField("required");
        try json.write(&[_][]const u8{ "id", "name" });
        try json.objectField("properties");
        try json.beginObject();
        try json.objectField("id");
        try json.print("{s}", .{"{\"type\":\"integer\"}"});
        try json.objectField("name");
        try json.print("{s}", .{"{\"type\":\"string\"}"});
        try json.objectField("parent");
        try json.print("{s}", .{"{\"type\":[\"integer\",\"null\"]}"});
        try json.objectField("components");
        try json.beginObject();
        try json.objectField("type");
        try json.write("object");
        try json.objectField("properties");
        try json.beginObject();
        for (component_specs) |spec| {
            try json.objectField(spec.name);
            try json.beginObject();
            try json.objectField("$ref");
            try json.print("\"#/$defs/{s}\"", .{spec.name});
            try json.endObject();
        }
        try json.endObject();
        try json.objectField("additionalProperties");
        try json.write(false);
        try json.endObject();
        try json.endObject();
        try json.endObject();
        try json.endObject();
        try json.endObject();
        try json.objectField("$defs");
        try json.beginObject();
        for (component_specs) |spec| {
            try json.objectField(spec.name);
            try writeComponentSchema(spec, json);
        }
        try json.endObject();
        try json.endObject();
    }
};

/// Writes a small valid RGBA PNG (`png_width` x `png_height`, a colour
/// gradient): signature, IHDR, one IDAT holding a stored (uncompressed) zlib
/// block, IEND. Every image viewer and MCP client accepts it.
pub fn encodeStubPng(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("\x89PNG\r\n\x1a\n");

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], png_width, .big);
    std.mem.writeInt(u32, ihdr[4..8], png_height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // colour type: RGBA
    ihdr[10] = 0; // compression
    ihdr[11] = 0; // filter
    ihdr[12] = 0; // interlace
    try writeChunk(writer, "IHDR", &ihdr);

    const row_len = 1 + png_width * 4;
    var raw: [png_height * row_len]u8 = undefined;
    for (0..png_height) |row| {
        raw[row * row_len] = 0; // filter: none
        for (0..png_width) |column| {
            const pixel = raw[row * row_len + 1 + column * 4 ..][0..4];
            pixel[0] = @intCast(column * 255 / (png_width - 1));
            pixel[1] = @intCast(row * 255 / (png_height - 1));
            pixel[2] = 96;
            pixel[3] = 255;
        }
    }
    // zlib stream: header, one final stored block, Adler-32 of the raw bytes.
    var idat: [2 + 5 + raw.len + 4]u8 = undefined;
    idat[0] = 0x78;
    idat[1] = 0x01;
    idat[2] = 0x01;
    std.mem.writeInt(u16, idat[3..5], raw.len, .little);
    std.mem.writeInt(u16, idat[5..7], ~@as(u16, raw.len), .little);
    @memcpy(idat[7 .. 7 + raw.len], &raw);
    std.mem.writeInt(u32, idat[7 + raw.len ..][0..4], std.hash.Adler32.hash(&raw), .big);
    try writeChunk(writer, "IDAT", &idat);

    try writeChunk(writer, "IEND", "");
}

fn writeChunk(writer: *std.Io.Writer, chunk_type: *const [4]u8, data: []const u8) std.Io.Writer.Error!void {
    try writer.writeInt(u32, @intCast(data.len), .big);
    var crc = std.hash.Crc32.init();
    crc.update(chunk_type);
    crc.update(data);
    try writer.writeAll(chunk_type);
    try writer.writeAll(data);
    try writer.writeInt(u32, crc.final(), .big);
}

test {
    _ = @import("stub_ops_tests.zig");
}
