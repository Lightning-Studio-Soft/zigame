const std = @import("std");
const api = @import("api.zig");
const Mailbox = @import("mailbox.zig").Mailbox;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A direct `Ops` that records which thread ran it and answers canned results.
const StubOps = struct {
    owner_thread: std.Thread.Id,
    calls: usize = 0,
    ran_on_owner: bool = true,
    play_state: api.PlayState = .stopped,
    /// The last name `rename` was given (the proxy's string must survive the hop).
    renamed: []const u8 = "",
    /// How many injections crossed the hop (the harness ops are proxied too).
    injections: usize = 0,
    /// The `limit` the last `history` call carried (a by-value argument that
    /// has to survive the hop).
    history_limit: usize = 0,
    /// The first entity the last `transform` named (a slice that has to survive).
    transformed: api.Entity = 0,
    /// How many entities the last `select` carried.
    selected: usize = 0,
    /// What `set_debug_draw` turned on (a by-value request across the hop).
    debug_draw: api.DebugDraw = .{},
    debug_view: api.DebugView = .none,
    /// The last rumble request that crossed the hop.
    rumbled: api.RumbleRequest = .{ .low = -1 },
    /// The last crowd requests that crossed the hop (by-value structs with a
    /// position array inside).
    crowd_spawned: api.CrowdSpawnRequest = .{ .entity = 0 },
    crowd_damaged: api.CrowdDamageRequest = .{ .entity = 0, .position = .{ 0, 0, 0 }, .radius = 0 },
    /// What the scene ops last carried across the hop.
    scene_mode: api.LoadMode = .replace,
    scene_path: [64]u8 = @splat(0),
    scene_path_len: usize = 0,
    scene_calls: usize = 0,
    /// The strength the last `ragdoll_pose` carried (and its pose text's length).
    posed_strength: ?f32 = null,
    posed_pose_len: usize = 0,

    fn noteScene(self: *StubOps, path: []const u8) void {
        self.scene_calls += 1;
        self.scene_path_len = @min(path.len, self.scene_path.len);
        @memcpy(self.scene_path[0..self.scene_path_len], path[0..self.scene_path_len]);
    }

    fn ops(self: *StubOps) api.Ops {
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn from(ctx: *anyopaque) *StubOps {
        const self: *StubOps = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (std.Thread.getCurrentId() != self.owner_thread) self.ran_on_owner = false;
        return self;
    }

    fn listEntities(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.EntitySummary {
        _ = from(ctx);
        const list = try allocator.alloc(api.EntitySummary, 2);
        list[0] = .{ .id = 7, .name = "Ground", .components = &.{} };
        list[1] = .{ .id = 9, .name = "Cube", .components = &.{} };
        return list;
    }
    fn getEntity(ctx: *anyopaque, allocator: std.mem.Allocator, entity: api.Entity) api.Error!api.EntityDetail {
        _ = from(ctx);
        _ = allocator;
        if (entity != 7) return error.NotFound;
        return .{ .id = 7, .name = "Ground", .parent = null, .children = &.{}, .components_json = "{}" };
    }
    fn spawn(ctx: *anyopaque, request: api.SpawnRequest) api.Error!api.Entity {
        _ = from(ctx);
        return @intCast(request.name.len);
    }
    fn setComponent(ctx: *anyopaque, request: api.SetComponentRequest) api.Error!void {
        _ = from(ctx);
        _ = request;
    }
    fn removeComponent(ctx: *anyopaque, entity: api.Entity, component: []const u8) api.Error!void {
        _ = from(ctx);
        _ = entity;
        _ = component;
    }
    fn rename(ctx: *anyopaque, entity: api.Entity, name: []const u8) api.Error!void {
        const self = from(ctx);
        _ = entity;
        self.renamed = name;
    }
    fn destroy(ctx: *anyopaque, entity: api.Entity) api.Error!void {
        _ = from(ctx);
        if (entity == 0) return error.NotFound;
    }
    fn loadScene(ctx: *anyopaque, path: []const u8) api.Error!void {
        _ = from(ctx);
        _ = path;
    }
    fn saveScene(ctx: *anyopaque, path: []const u8) api.Error!void {
        _ = from(ctx);
        _ = path;
    }
    fn sceneJson(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        _ = from(ctx);
        return allocator.dupe(u8, "{}");
    }
    fn loadSceneWith(ctx: *anyopaque, request: api.LoadSceneRequest) api.Error!void {
        const self = from(ctx);
        self.scene_mode = request.mode;
        self.noteScene(request.path);
    }
    fn listScenes(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.SceneInfo {
        _ = from(ctx);
        const list = try allocator.alloc(api.SceneInfo, 1);
        list[0] = .{ .path = "scenes/main.json", .loaded = true, .base = true, .active = true, .start = true, .entities = 3 };
        return list;
    }
    fn createScene(ctx: *anyopaque, path: []const u8) api.Error!void {
        from(ctx).noteScene(path);
    }
    fn duplicateScene(ctx: *anyopaque, request: api.DuplicateSceneRequest) api.Error!void {
        from(ctx).noteScene(request.to);
    }
    fn renameScene(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.RenameSceneRequest) api.Error!api.RenameSceneResult {
        from(ctx).noteScene(request.to);
        _ = allocator;
        return .{ .files = &.{}, .references = 2, .mentions = &.{} };
    }
    fn deleteScene(ctx: *anyopaque, request: api.DeleteSceneRequest) api.Error!void {
        from(ctx).noteScene(request.path);
        if (!request.force) return error.InvalidField;
    }
    fn setStartScene(ctx: *anyopaque, path: []const u8) api.Error!void {
        from(ctx).noteScene(path);
    }
    fn setActiveScene(ctx: *anyopaque, path: []const u8) api.Error!void {
        from(ctx).noteScene(path);
    }
    fn screenshot(ctx: *anyopaque, request: api.ScreenshotRequest) api.Error!void {
        _ = from(ctx);
        _ = request;
        return error.NotSupported;
    }
    fn bakeVat(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.BakeVatRequest) api.Error!api.BakeVatResult {
        _ = from(ctx);
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }
    fn fighterFrames(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.FighterFramesRequest) api.Error!api.FighterFramesResult {
        _ = from(ctx);
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }
    fn playSound(ctx: *anyopaque, request: api.PlaySoundRequest) api.Error!void {
        _ = from(ctx);
        _ = request;
        return error.NotSupported;
    }
    fn playCue(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.PlayCueRequest) api.Error![]u8 {
        _ = from(ctx);
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }
    fn importAsset(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.ImportAssetRequest) api.Error!api.ImportResult {
        _ = from(ctx);
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }
    fn listAssets(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.AssetSummary {
        _ = from(ctx);
        _ = allocator;
        return error.NotSupported;
    }
    fn removeAsset(ctx: *anyopaque, request: api.RemoveAssetRequest) api.Error!void {
        _ = from(ctx);
        _ = request;
        return error.NotSupported;
    }
    fn setPlayState(ctx: *anyopaque, state: api.PlayState) api.Error!void {
        from(ctx).play_state = state;
    }
    fn getPlayState(ctx: *anyopaque) api.PlayState {
        return from(ctx).play_state;
    }
    fn step(ctx: *anyopaque, frames: u32) api.Error!void {
        _ = from(ctx);
        _ = frames;
    }
    fn setTimeControls(_: *anyopaque, _: api.TimeControlsRequest) api.Error!void {
        return error.NotSupported;
    }
    fn playFromHere(_: *anyopaque, _: api.PlayFromHereRequest) api.Error!void {
        return error.NotSupported;
    }
    fn restartFromCheckpoint(_: *anyopaque) api.Error!void {
        return error.NotSupported;
    }
    fn logs(ctx: *anyopaque, allocator: std.mem.Allocator, max: u32) api.Error![]api.LogLine {
        _ = from(ctx);
        _ = max;
        return try allocator.alloc(api.LogLine, 0);
    }
    fn check(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.CheckResult {
        _ = from(ctx);
        _ = allocator;
        return .{ .ok = true, .diagnostics = &.{} };
    }
    fn checkpoint(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.CheckpointRequest) api.Error!api.CheckpointResult {
        _ = from(ctx);
        _ = allocator;
        _ = request;
        return .{ .commit = "", .files_changed = 0 };
    }
    fn listPlayChanges(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.PlayChangeList {
        _ = from(ctx);
        return .{ .playing = false, .overflowed = false, .changes = try allocator.alloc(api.PlayChange, 0) };
    }
    fn keepPlayChanges(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.KeptPlayChanges {
        _ = from(ctx);
        _ = allocator;
        return error.PlayInProgress;
    }
    fn discardPlayChanges(ctx: *anyopaque) api.Error!u32 {
        _ = from(ctx);
        return 3;
    }
    fn writePublishWorkflow(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.PublishWorkflowRequest) api.Error!api.PublishWorkflowResult {
        _ = from(ctx);
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }
    fn writeAgentFiles(ctx: *anyopaque) api.Error!api.AgentFilesResult {
        _ = from(ctx);
        return .{ .before = .stale, .port = 5151, .digest = 0xfeed, .guide_bytes = 100, .kept_bytes = 7 };
    }
    fn buildNative(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.NativeBuildRequest) api.Error!api.NativeBuildResult {
        _ = from(ctx);
        return .{
            .present = true,
            .ok = true,
            .compiled = request.force,
            .reloaded = false,
            .library = try allocator.dupe(u8, ".zigame/native/x/zigame-native.dll"),
            .compiler = try allocator.dupe(u8, "zig"),
            .milliseconds = 12,
            .components = &.{},
            .systems = &.{},
            .diagnostics = &.{},
            .fault = try allocator.dupe(u8, ""),
        };
    }
    fn schema(ctx: *anyopaque, allocator: std.mem.Allocator, component: ?[]const u8) api.Error![]const u8 {
        _ = from(ctx);
        _ = component;
        return try allocator.dupe(u8, "{}");
    }
    fn howTo(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.HowToRequest) api.Error![]const u8 {
        _ = from(ctx);
        return try allocator.dupe(u8, request.about);
    }
    // ─── Blender: arena answers cross the hop like any other ────────
    fn blenderStatus(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.BlenderStatusRequest) api.Error!api.BlenderStatus {
        _ = from(ctx);
        _ = request;
        return .{ .arena = try api.newArena(allocator), .found = true, .version = "5.2.2" };
    }
    fn setupBlender(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.BlenderSetupRequest) api.Error!api.BlenderSetupResult {
        _ = from(ctx);
        return .{ .arena = try api.newArena(allocator), .installed = true, .already = !request.force };
    }
    fn blenderRun(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.BlenderRunRequest) api.Error!api.BlenderRunResult {
        _ = from(ctx);
        const arena = try api.newArena(allocator);
        return .{ .arena = arena, .ok = true, .file = try arena.allocator().dupe(u8, request.file), .stage = request.stage };
    }
    fn blenderRender(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.BlenderRenderRequest) api.Error!api.BlenderRenderResult {
        _ = from(ctx);
        _ = request;
        return .{ .arena = try api.newArena(allocator), .ok = true };
    }
    fn blenderExport(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.BlenderExportRequest) api.Error!api.BlenderExportResult {
        _ = from(ctx);
        return .{ .arena = try api.newArena(allocator), .ok = true, .asset_path = request.to };
    }
    fn blenderStages(_: *anyopaque, allocator: std.mem.Allocator, _: api.BlenderStagesRequest) api.Error!api.BlenderStagesResult {
        return .{ .arena = try api.newArena(allocator) };
    }
    fn artCheck(ctx: *anyopaque, allocator: std.mem.Allocator, kind: api.ArtCheckKind, request: api.ArtCheckRequest) api.Error!api.ArtCheckResult {
        _ = from(ctx);
        _ = request;
        return .{ .arena = try api.newArena(allocator), .kind = kind, .ok = true };
    }

    // ─── The harness ops: enough to prove they cross the thread hop ──────
    fn injectInput(ctx: *anyopaque, request: api.InjectInputRequest) api.Error!void {
        const self = from(ctx);
        if (request.name.len == 0 and request.kind != .mouse_move) return error.InvalidField;
        self.injections += 1;
    }
    fn rumble(ctx: *anyopaque, request: api.RumbleRequest) api.Error!api.RumbleResult {
        const self = from(ctx);
        if (request.low > 1) return error.InvalidField;
        self.rumbled = request;
        return .{ .connected = 2, .delivered = 1, .muted = false, .frame = 42 };
    }
    fn getState(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.StateRequest) api.Error!api.StateResult {
        const self = from(ctx);
        _ = request;
        _ = self.calls;
        return .{
            .digest = 0xabc,
            .frame = 7,
            .play_state = self.play_state,
            .entity_count = 2,
            .entities_json = try allocator.dupe(u8, "[]"),
        };
    }
    fn events(ctx: *anyopaque, allocator: std.mem.Allocator, filter: api.EventFilter) api.Error![]api.EventRecord {
        _ = from(ctx);
        _ = filter;
        return allocator.alloc(api.EventRecord, 0);
    }
    fn probePixels(ctx: *anyopaque, request: api.ProbeRequest) api.Error!api.ProbeResult {
        _ = from(ctx);
        _ = request;
        return error.NotSupported;
    }
    fn runTests(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.TestRunRequest) api.Error!api.TestRunResult {
        _ = from(ctx);
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }
    fn bench(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.BenchRequest) api.Error!api.BenchResult {
        _ = from(ctx);
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }
    fn snapshot(ctx: *anyopaque, request: api.SnapshotRequest) api.Error!void {
        _ = from(ctx);
        if (request.name.len == 0) return error.InvalidField;
    }
    fn loadSnapshot(ctx: *anyopaque, name: []const u8) api.Error!void {
        _ = from(ctx);
        if (name.len == 0) return error.InvalidField;
        return error.NotFound;
    }
    fn replay(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.ReplayRequest) api.Error!api.ReplayResult {
        _ = from(ctx);
        _ = allocator;
        if (request.path.len == 0) return error.InvalidField;
        return error.NotSupported;
    }
    fn listSnapshots(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.SnapshotSummary {
        _ = from(ctx);
        return allocator.alloc(api.SnapshotSummary, 0);
    }
    fn listReplays(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.ReplaySummary {
        _ = from(ctx);
        return allocator.alloc(api.ReplaySummary, 0);
    }
    fn netSimulate(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.NetSimulateRequest) api.Error!api.NetSimulateResult {
        _ = ctx;
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }

    fn netStatus(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.NetStatus {
        _ = ctx;
        _ = allocator;
        return error.NotSupported;
    }

    fn getTimings(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.BenchResult {
        _ = from(ctx);
        return .{
            .frames = 3,
            .ms_per_frame = 1.5,
            .worst_frame_ms = 2,
            .systems = try allocator.alloc(api.BenchSystem, 0),
            .entities = 2,
            .draw_calls = 0,
            .allocations_per_frame = 0,
            .baseline_ms_per_frame = null,
            .regressed = false,
            .regression_ratio = 0,
            .regressed_system = "",
        };
    }
    fn getPerf(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.PerfResult {
        _ = from(ctx);
        return .{
            .budget_ms = 16.6,
            .playing = true,
            .frames = 3,
            .ms_per_frame = 1.5,
            .worst_frame_ms = 2,
            .last_frame_ms = 1.25,
            .window_frames = 3,
            .over_budget_frames = 0,
            .systems = try allocator.alloc(api.PerfSystem, 0),
            .entities = 2,
            .draw_calls = 0,
            .triangles = 0,
            .allocations_per_frame = 0,
            .memory_bytes = 4096,
            .peak_memory_bytes = 8192,
            .warnings = try allocator.alloc(api.PerfWarning, 0),
        };
    }
    fn reparent(ctx: *anyopaque, request: api.ReparentRequest) api.Error!void {
        _ = from(ctx);
        if (request.entity != 7) return error.NotFound;
    }
    fn duplicate(ctx: *anyopaque, allocator: std.mem.Allocator, entities: []const api.Entity) api.Error![]api.Entity {
        _ = from(ctx);
        const made = try allocator.alloc(api.Entity, entities.len);
        for (entities, made) |entity, *slot| slot.* = entity + 100;
        return made;
    }
    fn listPrefabs(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.PrefabSummary {
        _ = from(ctx);
        const list = try allocator.alloc(api.PrefabSummary, 1);
        list[0] = .{ .path = "prefabs/crate.json", .name = "Crate", .entities = 2, .used_by = 3, .in_scene = 1, .problem = "" };
        return list;
    }
    fn makePrefab(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.MakePrefabRequest) api.Error!api.MadePrefab {
        _ = from(ctx);
        _ = allocator;
        if (request.entity != 7) return error.NotFound;
        return .{ .path = request.path orelse "prefabs/seven.json", .entity = request.entity, .cleared = 0 };
    }
    fn instantiate(ctx: *anyopaque, request: api.InstantiateRequest) api.Error!api.Entity {
        _ = from(ctx);
        if (!std.mem.startsWith(u8, request.path, "prefabs/")) return error.InvalidField;
        return 70;
    }
    fn makeRagdoll(ctx: *anyopaque, request: api.MakeRagdollRequest) api.Error!api.Entity {
        _ = from(ctx);
        if (request.height < 0.3) return error.InvalidField;
        return 71;
    }
    fn breakNow(ctx: *anyopaque, entity: api.Entity) api.Error!u32 {
        _ = from(ctx);
        if (entity != 7) return error.NotFound;
        return 6;
    }
    fn ragdollPose(ctx: *anyopaque, request: api.RagdollPoseRequest) api.Error!void {
        const self = from(ctx);
        if (request.entity != 7) return error.NotFound;
        self.posed_strength = request.strength;
        self.posed_pose_len = if (request.pose_json) |json| json.len else 0;
    }
    fn crowdStats(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.CrowdStats {
        _ = from(ctx);
        const list = try allocator.alloc(api.CrowdStat, 1);
        list[0] = .{ .entity = 9, .name = try allocator.dupe(u8, "Swarm"), .alive = 250_000, .capacity = 300_000, .spawned = 250_000, .deaths = 0, .ticks = 600, .field_cells = 65_536, .field_rebuilds = 1, .phase_ms = .{ 0, 1.8, 5.4, 0.1, 7.4 }, .last_tick_ms = 7.2 };
        return .{ .threads = 8, .crowds = list };
    }
    fn clothStats(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.ClothStats {
        _ = from(ctx);
        return .{ .cloths = try allocator.alloc(api.ClothStat, 0) };
    }
    fn animationStates(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.AnimationStatesRequest) api.Error!api.AnimationStatesReport {
        _ = from(ctx);
        _ = allocator;
        return .{ .entity = request.entity };
    }
    fn animationGraph(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.AnimationGraphRequest) api.Error!api.AnimationGraphResult {
        _ = from(ctx);
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }

    fn limbStats(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.LimbStats {
        _ = from(ctx);
        return .{ .playing = false, .limbs = try allocator.alloc(api.LimbStat, 0) };
    }
    fn crowdSpawn(ctx: *anyopaque, request: api.CrowdSpawnRequest) api.Error!api.CrowdSpawnResult {
        const self = from(ctx);
        if (request.count == 0) return error.InvalidField;
        self.crowd_spawned = request;
        return .{ .spawned = request.count, .alive = request.count + 5 };
    }
    fn crowdDamage(ctx: *anyopaque, request: api.CrowdDamageRequest) api.Error!api.CrowdDamageResult {
        const self = from(ctx);
        self.crowd_damaged = request;
        return .{ .affected = 3, .killed = 2, .alive = 8 };
    }
    fn crowdQuery(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.CrowdQueryRequest) api.Error!api.CrowdQueryResult {
        _ = from(ctx);
        const units = try allocator.alloc(api.CrowdUnit, 1);
        units[0] = .{ .id = 1_048_577, .x = request.position[0], .y = 0, .z = request.position[2], .health = 1 };
        return .{ .count = 4, .units = units };
    }
    fn applyPrefab(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.ApplyPrefabRequest) api.Error!api.AppliedPrefab {
        _ = from(ctx);
        _ = allocator;
        if (request.entity != 7) return error.NotFound;
        return .{ .path = "prefabs/seven.json", .instances = 2 };
    }
    fn revertOverrides(ctx: *anyopaque, request: api.RevertOverridesRequest) api.Error!void {
        _ = from(ctx);
        if (request.entity != 7) return error.NotFound;
    }

    fn transform(ctx: *anyopaque, request: api.TransformRequest) api.Error!void {
        const self = from(ctx);
        if (request.entities.len == 0) return error.InvalidField;
        // The slice pointed into the caller's stack frame: it has to still read.
        self.transformed = request.entities[0];
    }
    fn select(ctx: *anyopaque, request: api.SelectRequest) api.Error!void {
        const self = from(ctx);
        self.selected = request.entities.len;
    }
    fn getSelection(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error!api.SelectionResult {
        _ = from(ctx);
        return .{ .primary = 7, .entities = try allocator.dupe(api.Entity, &.{7}), .names = try allocator.alloc([]const u8, 0) };
    }
    fn getDebugDraw(ctx: *anyopaque) api.Error!api.DebugDraw {
        return from(ctx).debug_draw;
    }
    fn setDebugDraw(ctx: *anyopaque, request: api.DebugDrawRequest) api.Error!api.DebugDraw {
        const self = from(ctx);
        self.debug_draw = (request.only orelse self.debug_draw).with(request.show).without(request.hide);
        return self.debug_draw;
    }
    fn debugView(ctx: *anyopaque, change: ?api.DebugView) api.Error!api.DebugView {
        const self = from(ctx);
        if (change) |view| self.debug_view = view;
        return self.debug_view;
    }

    // ─── Checkpoint history: enough to prove each one crosses the hop ────
    //
    // The results own arenas, and building one per stub answer would test the
    // arena rather than the mailbox, so only the two that answer a plain slice
    // return real values; the rest refuse. `history` is the one whose ARGUMENT
    // has to survive the hop, so it is recorded.
    fn history(ctx: *anyopaque, allocator: std.mem.Allocator, options: api.HistoryOptions) api.HistoryError!api.HistoryLog {
        const self = from(ctx);
        _ = allocator;
        self.history_limit = options.limit;
        return error.NotSupported;
    }
    fn startHistory(ctx: *anyopaque, allocator: std.mem.Allocator) api.HistoryError!api.CheckpointResult {
        _ = from(ctx);
        _ = allocator;
        return error.NotSupported;
    }
    fn planRollback(ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8) api.HistoryError!api.RollbackPlan {
        _ = from(ctx);
        _ = allocator;
        if (id.len == 0) return error.NotFound;
        return error.NotSupported;
    }
    fn rollback(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.RollbackRequest) api.HistoryError!api.RollbackResult {
        _ = from(ctx);
        _ = allocator;
        if (request.choices.deleted == null) return error.DeletedChoiceRequired;
        return error.NotSupported;
    }
    fn returnToLatest(ctx: *anyopaque, allocator: std.mem.Allocator, choices: api.RollbackChoices) api.HistoryError!api.RollbackResult {
        _ = from(ctx);
        _ = allocator;
        _ = choices;
        return error.AlreadyAtLatest;
    }
    fn saveVersion(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.SaveVersionRequest) api.HistoryError![]u8 {
        _ = from(ctx);
        // The name has to arrive intact: the proxy packed a slice of the
        // caller's stack frame and the owner thread reads it.
        return allocator.dupe(u8, request.name);
    }
    fn listVersions(ctx: *anyopaque, allocator: std.mem.Allocator) api.HistoryError!api.VersionList {
        _ = from(ctx);
        _ = allocator;
        return error.NotSupported;
    }
    fn deleteVersion(ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8) api.HistoryError!void {
        _ = from(ctx);
        _ = allocator;
        if (name.len == 0) return error.InvalidName;
    }
    fn fork(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.ForkRequest) api.HistoryError![]u8 {
        _ = from(ctx);
        return allocator.dupe(u8, request.name);
    }
    fn listForks(ctx: *anyopaque, allocator: std.mem.Allocator) api.HistoryError!api.ForkList {
        _ = from(ctx);
        _ = allocator;
        return error.NotSupported;
    }
    fn planSwitch(ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8) api.HistoryError!api.RollbackPlan {
        _ = from(ctx);
        _ = allocator;
        if (name.len == 0) return error.NotFound;
        return error.NotSupported;
    }
    fn switchTo(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.SwitchRequest) api.HistoryError!api.SwitchResult {
        _ = from(ctx);
        _ = allocator;
        if (request.choices.dirty == null) return error.DirtyChoiceRequired;
        return error.NotSupported;
    }
    fn makeMainLine(ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8) api.HistoryError!api.MakeMainLineResult {
        _ = from(ctx);
        _ = allocator;
        _ = name;
        return error.NotOnFork;
    }
    fn keepBoth(ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8) api.HistoryError!api.KeepBothResult {
        _ = from(ctx);
        _ = allocator;
        _ = name;
        return error.NotSupported;
    }
    fn compare(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.CompareRequest) api.HistoryError!api.Comparison {
        _ = from(ctx);
        _ = allocator;
        if (request.a.len == 0 or request.b.len == 0) return error.NotFound;
        return error.NotSupported;
    }
    fn setVariable(ctx: *anyopaque, request: api.SetVariableRequest) api.Error!void {
        _ = from(ctx);
        _ = request;
        return error.NotSupported;
    }
    fn spawnNow(ctx: *anyopaque, entity: api.Entity) api.Error!api.Entity {
        _ = ctx;
        return entity;
    }

    fn setBusVolume(ctx: *anyopaque, request: api.SetBusVolumeRequest) api.Error!void {
        _ = ctx;
        _ = request;
    }

    fn getBuses(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.BusVolume {
        _ = ctx;
        return allocator.alloc(api.BusVolume, 0);
    }

    fn getVariables(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.VariableValue {
        _ = from(ctx);
        return allocator.alloc(api.VariableValue, 0);
    }
    fn controllers(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.ControllersRequest) api.Error!api.ControllersResult {
        _ = from(ctx);
        _ = request;
        return .{ .local_players = 1, .in_match = false, .controllers = try allocator.alloc(api.ControllerInfo, 0) };
    }
    fn getInputMap(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.InputAction {
        _ = from(ctx);
        return allocator.alloc(api.InputAction, 0);
    }
    fn setInputMap(ctx: *anyopaque, request: api.SetInputMapRequest) api.Error!void {
        _ = from(ctx);
        _ = request;
    }
    fn saveGame(ctx: *anyopaque, request: api.SaveGameRequest) api.Error!void {
        _ = from(ctx);
        _ = request;
    }
    fn loadGame(ctx: *anyopaque, slot: []const u8) api.Error!void {
        _ = from(ctx);
        _ = slot;
        return error.NotFound;
    }
    fn listSaves(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.SaveSummary {
        _ = from(ctx);
        return allocator.alloc(api.SaveSummary, 0);
    }
    fn getProgress(ctx: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        _ = ctx;
        return allocator.dupe(u8, "{}");
    }

    fn resetProgress(ctx: *anyopaque) api.Error!void {
        _ = ctx;
    }

    fn playerSettings(_: *anyopaque, allocator: std.mem.Allocator, request: api.PlayerSettingsRequest) api.Error!api.PlayerSettings {
        return .{ .arena = try api.newArena(allocator), .player = request.player };
    }

    fn subtitles(_: *anyopaque, allocator: std.mem.Allocator, request: api.SubtitlesRequest) api.Error!api.Subtitles {
        return .{ .arena = try api.newArena(allocator), .place = request.place orelse .bottom };
    }

    fn checkColorblind(_: *anyopaque, allocator: std.mem.Allocator, request: api.ColorblindRequest) api.Error!api.ColorblindReport {
        return .{ .arena = try api.newArena(allocator), .refused = if (request.picture.len == 0) "name a picture" else "" };
    }

    fn startLevel(ctx: *anyopaque, level: []const u8) api.Error!void {
        _ = ctx;
        _ = level;
    }

    fn deleteSave(ctx: *anyopaque, slot: []const u8) api.Error!void {
        _ = from(ctx);
        _ = slot;
        return error.NotFound;
    }
    fn editTrail(ctx: *anyopaque, allocator: std.mem.Allocator, request: api.EditTrailRequest) api.Error![]u8 {
        _ = from(ctx);
        _ = allocator;
        _ = request;
        return error.NotSupported;
    }
    fn listAside(ctx: *anyopaque, allocator: std.mem.Allocator) api.HistoryError!api.AsideList {
        _ = from(ctx);
        _ = allocator;
        return error.NotSupported;
    }
    fn restoreAside(ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8) api.HistoryError!api.RestoreResult {
        _ = from(ctx);
        _ = allocator;
        _ = id;
        return error.NotFound;
    }
    fn deleteAside(_: *anyopaque, _: std.mem.Allocator, _: []const u8) api.HistoryError!api.DeletedAside {
        return error.NotFound;
    }

    fn showScreen(_: *anyopaque, _: api.ShowScreenRequest) api.Error!void {
        return error.NotSupported;
    }
    fn hideScreen(_: *anyopaque, _: api.HideScreenRequest) api.Error!void {
        return error.NotSupported;
    }
    fn getScreens(_: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.ScreenInfo {
        return allocator.alloc(api.ScreenInfo, 0);
    }
    fn screenLayout(_: *anyopaque, _: std.mem.Allocator, _: api.ScreenLayoutRequest) api.Error!api.ScreenLayout {
        return error.NotFound;
    }
    fn screenCheck(_: *anyopaque, _: std.mem.Allocator, _: api.ScreenCheckRequest) api.Error!api.ScreenCheck {
        return error.NotFound;
    }
    fn getTheme(_: *anyopaque, allocator: std.mem.Allocator) api.Error![]u8 {
        return allocator.dupe(u8, "{}");
    }
    fn listFonts(_: *anyopaque, _: std.mem.Allocator) api.Error![]api.FontEntry {
        return error.NotSupported;
    }
    fn setTheme(_: *anyopaque, _: api.SetThemeRequest) api.Error!void {
        return error.NotSupported;
    }
    fn setArtStyle(_: *anyopaque, _: std.mem.Allocator, _: api.SetArtStyleRequest) api.Error![]u8 {
        return error.NotSupported;
    }
    fn setWindowSettings(_: *anyopaque, _: []const u8) api.Error!void {
        return error.NotSupported;
    }
    fn getStrings(_: *anyopaque, allocator: std.mem.Allocator, _: []const u8) api.Error![]api.StringEntry {
        return allocator.alloc(api.StringEntry, 0);
    }
    fn setString(_: *anyopaque, _: api.SetStringRequest) api.Error!void {
        return error.NotSupported;
    }
    fn listTagColors(_: *anyopaque, allocator: std.mem.Allocator) api.Error![]api.TagColor {
        return allocator.alloc(api.TagColor, 0);
    }
    fn setTagColor(_: *anyopaque, _: api.TagColorRequest) api.Error!void {
        return error.NotSupported;
    }
    fn capture(_: *anyopaque, _: std.mem.Allocator, _: api.CaptureRequest) api.Error!api.CaptureResult {
        return error.NotSupported;
    }
    fn checkEngineUpdate(_: *anyopaque, _: std.mem.Allocator) api.Error![]u8 {
        return error.NotSupported;
    }
    fn applyEngineUpdate(_: *anyopaque, _: std.mem.Allocator) api.Error![]u8 {
        return error.NotSupported;
    }
    fn setUpdateChannel(_: *anyopaque, _: std.mem.Allocator, _: []const u8) api.Error![]u8 {
        return error.NotSupported;
    }
    fn rollbackEngineUpdate(_: *anyopaque, _: std.mem.Allocator) api.Error![]u8 {
        return error.NotSupported;
    }
    fn listEngines(_: *anyopaque, _: std.mem.Allocator) api.Error![]u8 {
        return error.NotSupported;
    }
    fn fetchEngine(_: *anyopaque, _: std.mem.Allocator, _: []const u8) api.Error![]u8 {
        return error.NotSupported;
    }
    fn keepEngine(_: *anyopaque, _: std.mem.Allocator) api.Error![]u8 {
        return error.NotSupported;
    }
    fn upgradeProject(_: *anyopaque, _: std.mem.Allocator, _: api.UpgradeRequest) api.Error![]u8 {
        return error.NotSupported;
    }
    fn behaviour(_: *anyopaque, _: std.mem.Allocator, _: api.BehaviourRequest) api.Error![]u8 {
        return error.NotSupported;
    }
    fn sampleSaves(_: *anyopaque, _: std.mem.Allocator, _: api.SampleSavesRequest) api.Error![]u8 {
        return error.NotSupported;
    }

    const vtable = api.Ops.VTable{
        .capture = capture,
        .checkEngineUpdate = checkEngineUpdate,
        .applyEngineUpdate = applyEngineUpdate,
        .rollbackEngineUpdate = rollbackEngineUpdate,
        .setUpdateChannel = setUpdateChannel,
        .listEngines = listEngines,
        .fetchEngine = fetchEngine,
        .keepEngine = keepEngine,
        .upgradeProject = upgradeProject,
        .behaviour = behaviour,
        .sampleSaves = sampleSaves,
        .listEntities = listEntities,
        .getEntity = getEntity,
        .spawn = spawn,
        .setComponent = setComponent,
        .removeComponent = removeComponent,
        .rename = rename,
        .destroy = destroy,
        .loadScene = loadScene,
        .saveScene = saveScene,
        .sceneJson = sceneJson,
        .loadSceneWith = loadSceneWith,
        .listScenes = listScenes,
        .createScene = createScene,
        .duplicateScene = duplicateScene,
        .renameScene = renameScene,
        .deleteScene = deleteScene,
        .setStartScene = setStartScene,
        .setActiveScene = setActiveScene,
        .screenshot = screenshot,
        .playSound = playSound,
        .playCue = playCue,
        .setVariable = setVariable,
        .getVariables = getVariables,
        .spawnNow = spawnNow,
        .setBusVolume = setBusVolume,
        .getBuses = getBuses,
        .showScreen = showScreen,
        .hideScreen = hideScreen,
        .getScreens = getScreens,
        .screenLayout = screenLayout,
        .screenCheck = screenCheck,
        .getTheme = getTheme,
        .listFonts = listFonts,
        .getWindowSettings = getTheme,
        .getPhysicsSettings = getTheme,
        .getAudioSettings = getTheme,
        .setAudioSettings = setWindowSettings,
        .getRenderingSettings = getTheme,
        .setRenderingSettings = setWindowSettings,
        .getMetadataSettings = getTheme,
        .setMetadataSettings = setWindowSettings,
        .getSnapSettings = getTheme,
        .setSnapSettings = setWindowSettings,
        .getEnvironment = getTheme,
        .setEnvironment = setWindowSettings,
        .getArtStyle = getTheme,
        .setArtStyle = setArtStyle,
        .listCameraBookmarks = getTheme,
        .setCameraBookmark = setWindowSettings,
        .deleteCameraBookmark = setWindowSettings,
        .listTagColors = listTagColors,
        .setTagColor = setTagColor,
        .setWindowSettings = setWindowSettings,
        .setPhysicsSettings = setWindowSettings,
        .setTheme = setTheme,
        .getStrings = getStrings,
        .setString = setString,
        .getInputMap = getInputMap,
        .setInputMap = setInputMap,
        .saveGame = saveGame,
        .loadGame = loadGame,
        .listSaves = listSaves,
        .deleteSave = deleteSave,
        .getProgress = getProgress,
        .resetProgress = resetProgress,
        .playerSettings = playerSettings,
        .subtitles = subtitles,
        .checkColorblind = checkColorblind,
        .startLevel = startLevel,
        .importAsset = importAsset,
        .listAssets = listAssets,
        .removeAsset = removeAsset,
        .setPlayState = setPlayState,
        .getPlayState = getPlayState,
        .step = step,
        .setTimeControls = setTimeControls,
        .playFromHere = playFromHere,
        .restartFromCheckpoint = restartFromCheckpoint,
        .logs = logs,
        .check = check,
        .checkpoint = checkpoint,
        .listPlayChanges = listPlayChanges,
        .keepPlayChanges = keepPlayChanges,
        .writePublishWorkflow = writePublishWorkflow,
        .writeAgentFiles = writeAgentFiles,
        .buildNative = buildNative,
        .blenderStatus = blenderStatus,
        .setupBlender = setupBlender,
        .blenderRun = blenderRun,
        .blenderRender = blenderRender,
        .blenderExport = blenderExport,
        .blenderStages = blenderStages,
        .artCheck = artCheck,
        .discardPlayChanges = discardPlayChanges,
        .schema = schema,
        .howTo = howTo,
        .injectInput = injectInput,
        .rumble = rumble,
        .controllers = controllers,
        .getState = getState,
        .events = events,
        .probePixels = probePixels,
        .runTests = runTests,
        .bench = bench,
        .snapshot = snapshot,
        .loadSnapshot = loadSnapshot,
        .replay = replay,
        .listSnapshots = listSnapshots,
        .listReplays = listReplays,
        .getTimings = getTimings,
        .netSimulate = netSimulate,
        .netStatus = netStatus,
        .fighterFrames = fighterFrames,
        .bakeVat = bakeVat,
        .getPerf = getPerf,
        .getPerfSettings = getTheme,
        .setPerfSettings = setWindowSettings,
        .getNetSettings = getTheme,
        .setNetSettings = setWindowSettings,
        .getSigning = getTheme,
        .setSigning = setWindowSettings,
        .testSigning = getTheme,
        .reparent = reparent,
        .duplicate = duplicate,
        .listPrefabs = listPrefabs,
        .makePrefab = makePrefab,
        .instantiate = instantiate,
        .makeRagdoll = makeRagdoll,
        .breakNow = breakNow,
        .ragdollPose = ragdollPose,
        .crowdStats = crowdStats,
        .clothStats = clothStats,
        .animationStates = animationStates,
        .animationGraph = animationGraph,
        .limbStats = limbStats,
        .crowdSpawn = crowdSpawn,
        .crowdDamage = crowdDamage,
        .crowdQuery = crowdQuery,
        .applyPrefab = applyPrefab,
        .revertOverrides = revertOverrides,
        .transform = transform,
        .select = select,
        .getSelection = getSelection,
        .getDebugDraw = getDebugDraw,
        .setDebugDraw = setDebugDraw,
        .debugView = debugView,
        .history = history,
        .startHistory = startHistory,
        .planRollback = planRollback,
        .rollback = rollback,
        .returnToLatest = returnToLatest,
        .saveVersion = saveVersion,
        .listVersions = listVersions,
        .deleteVersion = deleteVersion,
        .fork = fork,
        .listForks = listForks,
        .planSwitch = planSwitch,
        .switchTo = switchTo,
        .makeMainLine = makeMainLine,
        .keepBoth = keepBoth,
        .compare = compare,
        .listAside = listAside,
        .editTrail = editTrail,
        .restoreAside = restoreAside,
        .deleteAside = deleteAside,
    };
};

/// What the worker thread saw.
const WorkerResult = struct {
    entities: usize = 0,
    first_name: []const u8 = "",
    spawned: api.Entity = 0,
    destroy_missing: bool = false,
    play_state: api.PlayState = .stopped,
    screenshot_unsupported: bool = false,
    finished: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn worker(ops: api.Ops, allocator: std.mem.Allocator, out: *WorkerResult) void {
    defer out.finished.store(true, .release);
    const list = ops.listEntities(allocator) catch return;
    defer allocator.free(list);
    out.entities = list.len;
    out.first_name = list[0].name;
    out.spawned = ops.spawn(.{ .name = "Ball" }) catch return;
    ops.rename(out.spawned, "Marble") catch return;
    ops.destroy(0) catch |err| {
        out.destroy_missing = err == error.NotFound;
    };
    ops.setPlayState(.playing) catch return;
    out.play_state = ops.getPlayState();
    ops.screenshot(.{ .path = "x.png" }) catch |err| {
        out.screenshot_unsupported = err == error.NotSupported;
    };
}

test "a worker thread's calls run on the pumping thread and its results come back" {
    const io = std.testing.io;
    var stub = StubOps{ .owner_thread = std.Thread.getCurrentId() };
    var mailbox = Mailbox.init(io, stub.ops());
    var result = WorkerResult{};

    const thread = try std.Thread.spawn(.{}, worker, .{ mailbox.ops(), std.testing.allocator, &result });
    while (!result.finished.load(.acquire)) {
        _ = mailbox.pump();
        try std.Thread.yield();
    }
    thread.join();

    try expectEqual(@as(usize, 2), result.entities);
    try std.testing.expectEqualStrings("Ground", result.first_name);
    try expectEqual(@as(api.Entity, 4), result.spawned);
    try expect(result.destroy_missing);
    try expectEqual(api.PlayState.playing, result.play_state);
    try expect(result.screenshot_unsupported);
    try std.testing.expectEqualStrings("Marble", stub.renamed);
    try expectEqual(@as(usize, 7), stub.calls);
    try expect(stub.ran_on_owner);
    try expectEqual(@as(usize, 7), mailbox.executed);
    try expectEqual(@as(usize, 0), mailbox.pending);
}

fn askPlayState(ops: api.Ops, out: *api.PlayState) void {
    out.* = ops.getPlayState();
}

test "pumpBlocking waits for a request and returns after running it" {
    const io = std.testing.io;
    var stub = StubOps{ .owner_thread = std.Thread.getCurrentId(), .play_state = .paused };
    var mailbox = Mailbox.init(io, stub.ops());
    var state: api.PlayState = .stopped;
    const thread = try std.Thread.spawn(.{}, askPlayState, .{ mailbox.ops(), &state });
    const ran = mailbox.pumpBlocking();
    thread.join();
    try expectEqual(@as(usize, 1), ran);
    try expectEqual(api.PlayState.paused, state);
}

test "wake breaks pumpBlocking without a request" {
    const io = std.testing.io;
    var stub = StubOps{ .owner_thread = std.Thread.getCurrentId() };
    var mailbox = Mailbox.init(io, stub.ops());
    mailbox.wake();
    try expectEqual(@as(usize, 0), mailbox.pumpBlocking());
}

test "waitFor comes back for a call without running it, for a wake, and at its time" {
    const io = std.testing.io;
    var stub = StubOps{ .owner_thread = std.Thread.getCurrentId(), .play_state = .paused };
    var mailbox = Mailbox.init(io, stub.ops());
    // Nothing queued: its time, and not a pass more.
    mailbox.waitFor(0);
    mailbox.waitFor(1);
    mailbox.wake();
    const started = std.Io.Timestamp.now(io, .awake);
    mailbox.waitFor(60_000);
    var state: api.PlayState = .stopped;
    const thread = try std.Thread.spawn(.{}, askPlayState, .{ mailbox.ops(), &state });
    // A host drawing its next frame in a minute answers now.
    mailbox.waitFor(60_000);
    try expectEqual(@as(usize, 0), stub.calls);
    try expectEqual(@as(usize, 1), mailbox.pump());
    thread.join();
    try expectEqual(api.PlayState.paused, state);
    try std.testing.expect(started.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds() < 60_000);
}

test "pump with an empty queue runs nothing" {
    var stub = StubOps{ .owner_thread = std.Thread.getCurrentId() };
    var mailbox = Mailbox.init(std.testing.io, stub.ops());
    try expectEqual(@as(usize, 0), mailbox.pump());
    try expectEqual(@as(usize, 0), stub.calls);
}

test "close fails queued and later calls instead of blocking them" {
    const io = std.testing.io;
    var stub = StubOps{ .owner_thread = std.Thread.getCurrentId() };
    var mailbox = Mailbox.init(io, stub.ops());
    var result = WorkerResult{};
    const thread = try std.Thread.spawn(.{}, worker, .{ mailbox.ops(), std.testing.allocator, &result });
    // Let the worker queue its first call, then close without pumping.
    while (true) {
        mailbox.mutex.lockUncancelable(io);
        const queued = mailbox.pending;
        mailbox.mutex.unlock(io);
        if (queued > 0) break;
        try std.Thread.yield();
    }
    mailbox.close();
    thread.join();
    try expect(result.finished.load(.acquire));
    try expectEqual(@as(usize, 0), result.entities);
    try expectEqual(@as(usize, 0), stub.calls);
    try expectEqual(@as(usize, 0), mailbox.pumpBlocking());
    try std.testing.expectError(error.NotSupported, mailbox.ops().destroy(1));
}

fn askRumble(ops: api.Ops, out: *api.RumbleResult, refused: *bool) void {
    out.* = ops.rumble(.{ .low = 0.8, .high = 0.2, .seconds = 0.3, .pad = 2 }) catch return;
    _ = ops.rumble(.{ .low = 5 }) catch |err| {
        refused.* = err == error.InvalidField;
    };
}

test "a rumble from the MCP thread runs on the owner thread and its answer and refusal come back" {
    const io = std.testing.io;
    var stub = StubOps{ .owner_thread = std.Thread.getCurrentId() };
    var mailbox = Mailbox.init(io, stub.ops());
    var result = api.RumbleResult{ .connected = 0, .delivered = 0, .muted = true, .frame = 0 };
    var refused = false;
    const thread = try std.Thread.spawn(.{}, askRumble, .{ mailbox.ops(), &result, &refused });
    while (mailbox.executed < 2) {
        _ = mailbox.pump();
        try std.Thread.yield();
    }
    thread.join();
    try expect(stub.ran_on_owner);
    try expectEqual(@as(f32, 0.8), stub.rumbled.low);
    try expectEqual(@as(?u8, 2), stub.rumbled.pad);
    try expectEqual(@as(u8, 1), result.delivered);
    try expectEqual(@as(u64, 42), result.frame);
    try expect(refused);
}

const CrowdAnswers = struct {
    stats: ?api.CrowdStats = null,
    spawned: ?api.CrowdSpawnResult = null,
    damaged: ?api.CrowdDamageResult = null,
    queried: ?api.CrowdQueryResult = null,
    refused: bool = false,
};

fn askCrowd(ops: api.Ops, allocator: std.mem.Allocator, out: *CrowdAnswers) void {
    out.stats = ops.crowdStats(allocator) catch null;
    out.spawned = ops.crowdSpawn(.{ .entity = 9, .count = 40, .position = .{ 1, 2, 3 }, .radius = 2.5 }) catch null;
    _ = ops.crowdSpawn(.{ .entity = 9, .count = 0 }) catch |err| {
        out.refused = err == error.InvalidField;
    };
    out.damaged = ops.crowdDamage(.{ .entity = 9, .position = .{ 4, 0, 6 }, .radius = 3, .amount = 0.5 }) catch null;
    out.queried = ops.crowdQuery(allocator, .{ .entity = 9, .position = .{ 7, 0, 8 }, .radius = 1, .max = 1 }) catch null;
}

test "the crowd ops from the MCP thread run on the owner thread and their answers come back" {
    const io = std.testing.io;
    var stub = StubOps{ .owner_thread = std.Thread.getCurrentId() };
    var mailbox = Mailbox.init(io, stub.ops());
    var answers = CrowdAnswers{};
    const thread = try std.Thread.spawn(.{}, askCrowd, .{ mailbox.ops(), std.testing.allocator, &answers });
    while (mailbox.executed < 5) {
        _ = mailbox.pump();
        try std.Thread.yield();
    }
    thread.join();
    try expect(stub.ran_on_owner);
    const stats = answers.stats orelse return error.TestNoAnswer;
    defer {
        for (stats.crowds) |stat| std.testing.allocator.free(stat.name);
        std.testing.allocator.free(stats.crowds);
    }
    try expectEqual(@as(u32, 8), stats.threads);
    try expectEqual(@as(u32, 250_000), stats.crowds[0].alive);
    try std.testing.expectEqualStrings("Swarm", stats.crowds[0].name);
    const spawned = answers.spawned orelse return error.TestNoAnswer;
    try expectEqual(@as(u32, 40), spawned.spawned);
    try expectEqual(@as(f32, 3), stub.crowd_spawned.position.?[2]);
    try expectEqual(@as(f32, 2.5), stub.crowd_spawned.radius);
    try expect(answers.refused);
    const damaged = answers.damaged orelse return error.TestNoAnswer;
    try expectEqual(@as(u32, 2), damaged.killed);
    try expectEqual(@as(f32, 0.5), stub.crowd_damaged.amount);
    try expectEqual(@as(f32, 6), stub.crowd_damaged.position[2]);
    const queried = answers.queried orelse return error.TestNoAnswer;
    defer std.testing.allocator.free(queried.units);
    try expectEqual(@as(u32, 4), queried.count);
    try expectEqual(@as(f32, 7), queried.units[0].x);
}

fn askAgentFiles(ops: api.Ops, out: *?api.AgentFilesResult) void {
    out.* = ops.writeAgentFiles() catch null;
}

test "write_agent_files from the MCP thread runs on the owner thread and its answer comes back" {
    const io = std.testing.io;
    var stub = StubOps{ .owner_thread = std.Thread.getCurrentId() };
    var mailbox = Mailbox.init(io, stub.ops());
    var result: ?api.AgentFilesResult = null;
    const thread = try std.Thread.spawn(.{}, askAgentFiles, .{ mailbox.ops(), &result });
    while (mailbox.executed < 1) {
        _ = mailbox.pump();
        try std.Thread.yield();
    }
    thread.join();
    try expect(stub.ran_on_owner);
    const answer = result orelse return error.TestNoAnswer;
    try expectEqual(api.AgentGuideState.stale, answer.before);
    try expectEqual(@as(u16, 5151), answer.port);
    try expectEqual(@as(u64, 0xfeed), answer.digest);
    try expectEqual(@as(usize, 7), answer.kept_bytes);
}

fn askBuildNative(ops: api.Ops, out: *?api.NativeBuildResult) void {
    out.* = ops.buildNative(std.heap.page_allocator, .{ .force = true }) catch null;
}

test "build_native from the MCP thread runs on the owner thread, with its request, and its answer comes back" {
    const io = std.testing.io;
    var stub = StubOps{ .owner_thread = std.Thread.getCurrentId() };
    var mailbox = Mailbox.init(io, stub.ops());
    var result: ?api.NativeBuildResult = null;
    const thread = try std.Thread.spawn(.{}, askBuildNative, .{ mailbox.ops(), &result });
    while (mailbox.executed < 1) {
        _ = mailbox.pump();
        try std.Thread.yield();
    }
    thread.join();
    try expect(stub.ran_on_owner);
    const answer = result orelse return error.TestNoAnswer;
    defer @import("native_ops.zig").freeResult(std.heap.page_allocator, answer);
    try expect(answer.compiled); // the request's `force` crossed the hop
    try std.testing.expectEqualStrings(".zigame/native/x/zigame-native.dll", answer.library);
}

// ─── Several scenes: every scene op crosses the hop ─────────────────

const SceneWorkerResult = struct {
    listed: usize = 0,
    references: u32 = 0,
    delete_refused: bool = false,
    finished: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn sceneWorker(ops: api.Ops, allocator: std.mem.Allocator, out: *SceneWorkerResult) void {
    defer out.finished.store(true, .release);
    ops.loadSceneWith(.{ .path = "scenes/level1.json", .mode = .additive }) catch return;
    const list = ops.listScenes(allocator) catch return;
    defer allocator.free(list);
    out.listed = list.len;
    ops.createScene("scenes/level3.json") catch return;
    ops.duplicateScene(.{ .from = "scenes/level1.json", .to = "scenes/level4.json" }) catch return;
    const renamed = ops.renameScene(allocator, .{ .from = "scenes/level4.json", .to = "scenes/level5.json" }) catch return;
    out.references = renamed.references;
    ops.deleteScene(.{ .path = "scenes/level5.json" }) catch |err| {
        out.delete_refused = err == error.InvalidField;
    };
    ops.setStartScene("scenes/level1.json") catch return;
    // The last one, so its path is what the stub holds at the end.
    ops.setActiveScene("scenes/level1.json") catch return;
}

const KitAnswers = struct {
    pieces: u32 = 0,
    break_refused: bool = false,
    pose_refused: bool = false,
};

fn askKit(ops: api.Ops, out: *KitAnswers) void {
    out.pieces = ops.breakNow(7) catch 0;
    _ = ops.breakNow(8) catch |err| {
        out.break_refused = err == error.NotFound;
    };
    ops.ragdollPose(.{ .entity = 7, .strength = 0.25, .pose_json = "{\"Head\":10}" }) catch return;
    ops.ragdollPose(.{ .entity = 9 }) catch |err| {
        out.pose_refused = err == error.NotFound;
    };
}

test "break_now and ragdoll_pose from the MCP thread run on the owner thread, and their answers and refusals come back" {
    const io = std.testing.io;
    var stub = StubOps{ .owner_thread = std.Thread.getCurrentId() };
    var mailbox = Mailbox.init(io, stub.ops());
    var answers: KitAnswers = .{};
    const thread = try std.Thread.spawn(.{}, askKit, .{ mailbox.ops(), &answers });
    while (mailbox.executed < 4) {
        _ = mailbox.pump();
        try std.Thread.yield();
    }
    thread.join();
    try expect(stub.ran_on_owner);
    try expectEqual(@as(u32, 6), answers.pieces);
    try expect(answers.break_refused);
    try expect(answers.pose_refused);
    try expectEqual(@as(?f32, 0.25), stub.posed_strength);
    try expectEqual(@as(usize, 11), stub.posed_pose_len);
}

test "every scene op runs on the owner thread and its arguments and answers cross the hop" {
    const io = std.testing.io;
    var stub = StubOps{ .owner_thread = std.Thread.getCurrentId() };
    var mailbox = Mailbox.init(io, stub.ops());
    var result = SceneWorkerResult{};
    const thread = try std.Thread.spawn(.{}, sceneWorker, .{ mailbox.ops(), std.testing.allocator, &result });
    while (!result.finished.load(.acquire)) {
        _ = mailbox.pump();
        try std.Thread.yield();
    }
    thread.join();
    try expectEqual(api.LoadMode.additive, stub.scene_mode);
    try expectEqual(@as(usize, 1), result.listed);
    try expectEqual(@as(u32, 2), result.references);
    try expect(result.delete_refused);
    try std.testing.expectEqualStrings("scenes/level1.json", stub.scene_path[0..stub.scene_path_len]);
    try expectEqual(@as(usize, 7), stub.scene_calls);
    try expectEqual(@as(usize, 8), mailbox.executed);
    try expect(stub.ran_on_owner);
}
