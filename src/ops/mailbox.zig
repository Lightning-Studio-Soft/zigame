//! The thread hop for `api.Ops` (docs/ARCHITECTURE.md "Threading"): worker threads
//! (the MCP listener, later the agent reader) never touch the World. They get a
//! proxy `Ops` from `Mailbox.ops()` whose every call packs its arguments into a
//! `Request` on the caller's stack, appends it to the queue and blocks until the
//! owner thread has executed it. The owner calls `pump()` between frames (or
//! `pumpBlocking()` when it has nothing else to do), which runs each queued request
//! against the direct `Ops` and wakes its caller.
//!
//! Results are produced by the direct implementation with the allocator the caller
//! passed, so they survive the hop and belong to the caller as usual.
const std = @import("std");
const api = @import("api.zig");
const old_name = @import("../ecs/old_name.zig");

const Allocator = std.mem.Allocator;

pub const Mailbox = struct {
    io: std.Io,
    /// The implementation the owner thread runs requests against.
    direct: api.Ops,
    mutex: std.Io.Mutex = .init,
    /// Signalled when a request is queued (wakes `pumpBlocking`).
    queued: std.Io.Condition = .init,
    /// Broadcast when a request completes (wakes the blocked callers).
    completed: std.Io.Condition = .init,
    head: ?*Request = null,
    tail: ?*Request = null,
    /// Requests queued but not yet executed.
    pending: usize = 0,
    /// Requests executed so far (tests and diagnostics).
    executed: usize = 0,
    /// Set by `wake` so a `pumpBlocking` in progress returns without a request.
    woken: bool = false,
    /// After `close`: queued and future calls fail with `error.NotSupported`.
    closed: bool = false,
    /// **What the owner thread is running now**, read from other threads: the
    /// call's tag + 1 (0: nothing). 16 bits: wasm32 has no 64-bit atomics.
    /// In the editor the owner is the frame thread, so a long tool call holds
    /// the frame; the editor driver's timeout says so instead of blaming a
    /// hidden window (run 6: `blender_run`).
    running_tag: std.atomic.Value(u16) = .init(0),
    /// **Calls answered later** (`ops/blender_background.zig`): the owner may
    /// take a call out of the queue and answer it once its work is done, so
    /// a Blender job never holds the frame. Null: every call runs in line.
    deferrer: ?Deferrer = null,

    /// Who takes calls to answer later, on the owner thread.
    pub const Deferrer = struct {
        ctx: *anyopaque,
        /// Take `request` (true: it is answered later through `answer` or
        /// `fail`), or leave it to run in line (false).
        take: *const fn (ctx: *anyopaque, request: *Request) bool,
        /// From `close`: answer (or fail) every call taken.
        close: *const fn (ctx: *anyopaque) void,
    };

    /// One queued call: the arguments and, after execution, the result.
    pub const Request = struct {
        call: Call,
        done: bool = false,
        next: ?*Request = null,
        /// Who hears the caller's old names (`ecs/old_name.zig`): the call
        /// runs on the owner thread, and the caller waits for it.
        heard: ?*old_name.Heard = null,
    };

    /// The vtable methods as data, one variant per `api.Ops.VTable` entry.
    pub const Call = union(enum) {
        list_entities: struct { allocator: Allocator, result: api.Error![]api.EntitySummary = undefined },
        get_entity: struct { allocator: Allocator, entity: api.Entity, result: api.Error!api.EntityDetail = undefined },
        spawn: struct { request: api.SpawnRequest, result: api.Error!api.Entity = undefined },
        set_component: struct { request: api.SetComponentRequest, result: api.Error!void = undefined },
        remove_component: struct { entity: api.Entity, component: []const u8, result: api.Error!void = undefined },
        rename: struct { entity: api.Entity, name: []const u8, result: api.Error!void = undefined },
        destroy: struct { entity: api.Entity, result: api.Error!void = undefined },
        load_scene: struct { path: []const u8, result: api.Error!void = undefined },
        save_scene: struct { path: []const u8, result: api.Error!void = undefined },
        scene_json: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        load_scene_with: struct { request: api.LoadSceneRequest, result: api.Error!void = undefined },
        list_scenes: struct { allocator: Allocator, result: api.Error![]api.SceneInfo = undefined },
        create_scene: struct { path: []const u8, result: api.Error!void = undefined },
        duplicate_scene: struct { request: api.DuplicateSceneRequest, result: api.Error!void = undefined },
        rename_scene: struct { allocator: Allocator, request: api.RenameSceneRequest, result: api.Error!api.RenameSceneResult = undefined },
        delete_scene: struct { request: api.DeleteSceneRequest, result: api.Error!void = undefined },
        set_start_scene: struct { path: []const u8, result: api.Error!void = undefined },
        set_active_scene: struct { path: []const u8, result: api.Error!void = undefined },
        screenshot: struct { request: api.ScreenshotRequest, result: api.Error!void = undefined },
        capture: struct { allocator: Allocator, request: api.CaptureRequest, result: api.Error!api.CaptureResult = undefined },
        play_sound: struct { request: api.PlaySoundRequest, result: api.Error!void = undefined },
        play_cue: struct { allocator: Allocator, request: api.PlayCueRequest, result: api.Error![]u8 = undefined },
        set_variable: struct { request: api.SetVariableRequest, result: api.Error!void = undefined },
        get_variables: struct { allocator: Allocator, result: api.Error![]api.VariableValue = undefined },
        spawn_now: struct { entity: api.Entity, result: api.Error!api.Entity = undefined },
        unpack_spawner: struct { entity: api.Entity, result: api.Error!api.UnpackedSpawner = undefined },
        set_bus_volume: struct { request: api.SetBusVolumeRequest, result: api.Error!void = undefined },
        get_buses: struct { allocator: Allocator, result: api.Error![]api.BusVolume = undefined },
        show_screen: struct { request: api.ShowScreenRequest, result: api.Error!void = undefined },
        hide_screen: struct { request: api.HideScreenRequest, result: api.Error!void = undefined },
        get_screens: struct { allocator: Allocator, result: api.Error![]api.ScreenInfo = undefined },
        screen_layout: struct { allocator: Allocator, request: api.ScreenLayoutRequest, result: api.Error!api.ScreenLayout = undefined },
        screen_check: struct { allocator: Allocator, request: api.ScreenCheckRequest, result: api.Error!api.ScreenCheck = undefined },
        get_theme: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        list_fonts: struct { allocator: Allocator, result: api.Error![]api.FontEntry = undefined },
        get_window_settings: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        get_physics_settings: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        get_audio_settings: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        get_rendering_settings: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        get_metadata_settings: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        set_window_settings: struct { json: []const u8, result: api.Error!void = undefined },
        set_physics_settings: struct { json: []const u8, result: api.Error!void = undefined },
        set_audio_settings: struct { json: []const u8, result: api.Error!void = undefined },
        set_rendering_settings: struct { json: []const u8, result: api.Error!void = undefined },
        get_snap_settings: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        set_snap_settings: struct { json: []const u8, result: api.Error!void = undefined },
        get_environment: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        set_environment: struct { json: []const u8, result: api.Error!void = undefined },
        get_art_style: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        edit_trail: struct { allocator: Allocator, request: api.EditTrailRequest, result: api.Error![]u8 = undefined },
        set_art_style: struct { allocator: Allocator, request: api.SetArtStyleRequest, result: api.Error![]u8 = undefined },
        list_camera_bookmarks: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        set_camera_bookmark: struct { json: []const u8, result: api.Error!void = undefined },
        delete_camera_bookmark: struct { key: []const u8, result: api.Error!void = undefined },
        list_tag_colors: struct { allocator: Allocator, result: api.Error![]api.TagColor = undefined },
        set_tag_color: struct { request: api.TagColorRequest, result: api.Error!void = undefined },
        set_metadata_settings: struct { json: []const u8, result: api.Error!void = undefined },
        set_theme: struct { request: api.SetThemeRequest, result: api.Error!void = undefined },
        get_strings: struct { allocator: Allocator, language: []const u8, result: api.Error![]api.StringEntry = undefined },
        set_string: struct { request: api.SetStringRequest, result: api.Error!void = undefined },
        get_input_map: struct { allocator: Allocator, result: api.Error![]api.InputAction = undefined },
        get_input_contexts: struct { allocator: Allocator, result: api.Error![]api.InputContextInfo = undefined },
        set_input_map: struct { request: api.SetInputMapRequest, result: api.Error!void = undefined },
        save_game: struct { request: api.SaveGameRequest, result: api.Error!void = undefined },
        load_game: struct { slot: []const u8, result: api.Error!void = undefined },
        list_saves: struct { allocator: Allocator, result: api.Error![]api.SaveSummary = undefined },
        delete_save: struct { slot: []const u8, result: api.Error!void = undefined },
        get_progress: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        reset_progress: struct { result: api.Error!void = undefined },
        start_level: struct { level: []const u8, result: api.Error!void = undefined },
        import_asset: struct { allocator: Allocator, request: api.ImportAssetRequest, result: api.Error!api.ImportResult = undefined },
        list_assets: struct { allocator: Allocator, result: api.Error![]api.AssetSummary = undefined },
        remove_asset: struct { request: api.RemoveAssetRequest, result: api.Error!void = undefined },
        remove_file: struct { allocator: Allocator, request: api.RemoveFileRequest, result: api.Error!api.RemovedFile = undefined },
        import_assets: struct { allocator: Allocator, request: api.ImportAssetsRequest, result: api.Error!api.ImportAssetsResult = undefined },
        fetch_asset: struct { allocator: Allocator, request: api.FetchAssetRequest, result: api.Error!api.ImportAssetsResult = undefined },
        credit_asset: struct { request: api.CreditAssetRequest, result: api.Error!void = undefined },
        // Tripo: its calls reach Tripo from the owner thread, as
        // fetch_asset's download does; tripo_generate is asked first.
        tripo_check: struct { allocator: Allocator, request: api.TripoPicturesRequest, result: api.Error!api.TripoPlanResult = undefined },
        tripo_generate: struct { allocator: Allocator, request: api.TripoGenerateRequest, result: api.Error!api.TripoPlanResult = undefined },
        tripo_poll: struct { allocator: Allocator, request: api.TripoJobRequest, result: api.Error!api.TripoJobResult = undefined },
        tripo_download: struct { allocator: Allocator, request: api.TripoJobRequest, result: api.Error!api.TripoJobResult = undefined },
        tripo_import: struct { allocator: Allocator, request: api.TripoImportRequest, result: api.Error!api.TripoJobResult = undefined },
        tripo_clean: struct { allocator: Allocator, request: api.TripoCleanRequest, result: api.Error!api.TripoJobResult = undefined },
        tripo_jobs: struct { allocator: Allocator, result: api.Error!api.TripoJobsResult = undefined },
        make_sound: struct { allocator: Allocator, request: api.MakeSoundRequest, result: api.Error!api.MadeAudio = undefined },
        make_music: struct { allocator: Allocator, request: api.MakeMusicRequest, result: api.Error!api.MadeAudio = undefined },
        aim: struct { request: api.AimRequest, result: api.Error!api.Aimed = undefined },
        place: struct { allocator: Allocator, request: api.PlaceRequest, result: api.Error!api.Placed = undefined },
        copies: struct { allocator: Allocator, request: api.CopiesRequest, result: api.Error!api.Copies = undefined },
        play_look: struct { allocator: Allocator, request: api.PlayLookRequest, result: api.Error!api.PlayLookResult = undefined },
        get_entities: struct { allocator: Allocator, request: api.GetEntitiesRequest, result: api.Error!api.EntitiesRead = undefined },
        edit_entities: struct { allocator: Allocator, request: api.EditEntitiesRequest, result: api.Error!api.EditedEntities = undefined },
        make_texture: struct { allocator: Allocator, request: api.MakeTextureRequest, result: api.Error!api.MadeTexture = undefined },
        get_timeline: struct { allocator: Allocator, request: api.GetTimelineRequest, result: api.Error!api.TimelineAnswer = undefined },
        set_timeline: struct { allocator: Allocator, request: api.SetTimelineRequest, result: api.Error!api.TimelineAnswer = undefined },
        timeline_strip: struct { allocator: Allocator, request: api.TimelineStripRequest, result: api.Error!api.TimelineAnswer = undefined },
        play_timeline: struct { allocator: Allocator, request: api.PlayTimelineRequest, result: api.Error!api.TimelineAnswer = undefined },
        effects: struct { allocator: Allocator, request: api.EffectsRequest, result: api.Error!api.EffectsReport = undefined },
        make_effect: struct { allocator: Allocator, request: api.MakeEffectRequest, result: api.Error!api.MadeEffect = undefined },
        effect_strip: struct { allocator: Allocator, request: api.EffectStripRequest, result: api.Error!api.EffectStrip = undefined },
        bake_effect: struct { allocator: Allocator, request: api.BakeEffectRequest, result: api.Error!api.BakedEffect = undefined },
        lane_new: struct { allocator: Allocator, request: api.LaneNewRequest, result: api.Error!api.LaneAnswer = undefined },
        lane_ls: struct { allocator: Allocator, result: api.Error!api.LaneList = undefined },
        lane_stop: struct { allocator: Allocator, name: []const u8, result: api.Error!api.LaneAnswer = undefined },
        lane_rm: struct { allocator: Allocator, request: api.LaneRmRequest, result: api.Error!api.LaneAnswer = undefined },
        lane_keep: struct { allocator: Allocator, request: api.LaneKeepRequest, result: api.Error!api.LaneKeepAnswer = undefined },
        // `merge_lane` (`merge_background.zig` takes it off the frame).
        merge_lane: struct { allocator: Allocator, request: api.MergeLaneRequest, result: api.Error!api.MergeLaneAnswer = undefined },
        set_play_state: struct { state: api.PlayState, result: api.Error!void = undefined },
        get_play_state: struct { result: api.PlayState = undefined },
        step: struct { frames: u32, result: api.Error!void = undefined },
        set_time_controls: struct { request: api.TimeControlsRequest, result: api.Error!void = undefined },
        play_from_here: struct { request: api.PlayFromHereRequest, result: api.Error!void = undefined },
        restart_from_checkpoint: struct { result: api.Error!void = undefined },
        logs: struct { allocator: Allocator, max: u32, result: api.Error![]api.LogLine = undefined },
        check: struct { allocator: Allocator, result: api.Error!api.CheckResult = undefined },
        checkpoint: struct { allocator: Allocator, request: api.CheckpointRequest, result: api.Error!api.CheckpointResult = undefined },
        list_play_changes: struct { allocator: Allocator, result: api.Error!api.PlayChangeList = undefined },
        keep_play_changes: struct { allocator: Allocator, result: api.Error!api.KeptPlayChanges = undefined },
        write_publish_workflow: struct { allocator: Allocator, request: api.PublishWorkflowRequest, result: api.Error!api.PublishWorkflowResult = undefined },
        write_agent_files: struct { result: api.Error!api.AgentFilesResult = undefined },
        build_native: struct { allocator: Allocator, request: api.NativeBuildRequest, result: api.Error!api.NativeBuildResult = undefined },
        blender_status: struct { allocator: Allocator, request: api.BlenderStatusRequest, result: api.Error!api.BlenderStatus = undefined },
        setup_blender: struct { allocator: Allocator, request: api.BlenderSetupRequest, result: api.Error!api.BlenderSetupResult = undefined },
        blender_run: struct { allocator: Allocator, request: api.BlenderRunRequest, result: api.Error!api.BlenderRunResult = undefined },
        blender_render: struct { allocator: Allocator, request: api.BlenderRenderRequest, result: api.Error!api.BlenderRenderResult = undefined },
        blender_export: struct { allocator: Allocator, request: api.BlenderExportRequest, result: api.Error!api.BlenderExportResult = undefined },
        art_check: struct { allocator: Allocator, kind: api.ArtCheckKind, request: api.ArtCheckRequest, result: api.Error!api.ArtCheckResult = undefined },
        discard_play_changes: struct { result: api.Error!u32 = undefined },
        schema: struct { allocator: Allocator, component: ?[]const u8, result: api.Error![]const u8 = undefined },
        how_to: struct { allocator: Allocator, request: api.HowToRequest, result: api.Error![]const u8 = undefined },
        inject_input: struct { request: api.InjectInputRequest, result: api.Error!void = undefined },
        rumble: struct { request: api.RumbleRequest, result: api.Error!api.RumbleResult = undefined },
        controllers: struct { allocator: Allocator, request: api.ControllersRequest, result: api.Error!api.ControllersResult = undefined },
        player_settings: struct { allocator: Allocator, request: api.PlayerSettingsRequest, result: api.Error!api.PlayerSettings = undefined },
        subtitles: struct { allocator: Allocator, request: api.SubtitlesRequest, result: api.Error!api.Subtitles = undefined },
        check_colorblind: struct { allocator: Allocator, request: api.ColorblindRequest, result: api.Error!api.ColorblindReport = undefined },
        get_state: struct { allocator: Allocator, request: api.StateRequest, result: api.Error!api.StateResult = undefined },
        events: struct { allocator: Allocator, filter: api.EventFilter, result: api.Error![]api.EventRecord = undefined },
        probe_pixels: struct { request: api.ProbeRequest, result: api.Error!api.ProbeResult = undefined },
        run_tests: struct { allocator: Allocator, request: api.TestRunRequest, result: api.Error!api.TestRunResult = undefined },
        bench: struct { allocator: Allocator, request: api.BenchRequest, result: api.Error!api.BenchResult = undefined },
        snapshot: struct { request: api.SnapshotRequest, result: api.Error!void = undefined },
        load_snapshot: struct { name: []const u8, result: api.Error!void = undefined },
        replay: struct { allocator: Allocator, request: api.ReplayRequest, result: api.Error!api.ReplayResult = undefined },
        list_snapshots: struct { allocator: Allocator, result: api.Error![]api.SnapshotSummary = undefined },
        list_replays: struct { allocator: Allocator, result: api.Error![]api.ReplaySummary = undefined },
        get_timings: struct { allocator: Allocator, result: api.Error!api.BenchResult = undefined },
        net_simulate: struct { allocator: Allocator, request: api.NetSimulateRequest, result: api.Error!api.NetSimulateResult = undefined },
        net_status: struct { allocator: Allocator, result: api.Error!api.NetStatus = undefined },
        judged_shots: struct { allocator: Allocator, request: api.JudgedShotsRequest, result: api.Error![]u8 = undefined },
        who_is_told: struct { allocator: Allocator, request: api.WhoIsToldRequest, result: api.Error![]u8 = undefined },
        allow_game_network: struct { allocator: Allocator, request: []const u8, result: api.Error!api.GameNetworkAnswer = undefined },
        set_agent_model: struct { allocator: Allocator, request: api.AgentModelRequest, result: api.Error!api.AgentModelChoice = undefined },
        fighter_frames: struct { allocator: Allocator, request: api.FighterFramesRequest, result: api.Error!api.FighterFramesResult = undefined },
        bake_vat: struct { allocator: Allocator, request: api.BakeVatRequest, result: api.Error!api.BakeVatResult = undefined },
        render_asset: struct { allocator: Allocator, request: api.RenderAssetRequest, result: api.Error!api.RenderAssetResult = undefined },
        get_perf: struct { allocator: Allocator, result: api.Error!api.PerfResult = undefined },
        perf_report: struct { allocator: Allocator, request: api.PerfReportRequest, result: api.Error!api.PerfReport = undefined },
        memory_report: struct { allocator: Allocator, request: api.MemoryReportRequest, result: api.Error!api.MemoryReport = undefined },
        get_perf_settings: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        set_perf_settings: struct { json: []const u8, result: api.Error!void = undefined },
        get_net_settings: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        set_net_settings: struct { json: []const u8, result: api.Error!void = undefined },
        get_signing: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        set_signing: struct { json: []const u8, result: api.Error!void = undefined },
        test_signing: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        check_engine_update: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        apply_engine_update: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        rollback_engine_update: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        set_update_channel: struct { allocator: Allocator, channel: []const u8, result: api.Error![]u8 = undefined },
        list_engines: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        fetch_engine: struct { allocator: Allocator, version: []const u8, result: api.Error![]u8 = undefined },
        keep_engine: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        upgrade_project: struct { allocator: Allocator, request: api.UpgradeRequest, result: api.Error![]u8 = undefined },
        behaviour: struct { allocator: Allocator, request: api.BehaviourRequest, result: api.Error![]u8 = undefined },
        sample_saves: struct { allocator: Allocator, request: api.SampleSavesRequest, result: api.Error![]u8 = undefined },
        reparent: struct { request: api.ReparentRequest, result: api.Error!void = undefined },
        duplicate: struct { allocator: Allocator, entities: []const api.Entity, result: api.Error![]api.Entity = undefined },
        list_prefabs: struct { allocator: Allocator, result: api.Error![]api.PrefabSummary = undefined },
        make_prefab: struct { allocator: Allocator, request: api.MakePrefabRequest, result: api.Error!api.MadePrefab = undefined },
        instantiate: struct { request: api.InstantiateRequest, result: api.Error!api.Entity = undefined },
        make_ragdoll: struct { request: api.MakeRagdollRequest, result: api.Error!api.Entity = undefined },
        break_now: struct { entity: api.Entity, result: api.Error!u32 = undefined },
        ragdoll_pose: struct { request: api.RagdollPoseRequest, result: api.Error!void = undefined },
        crowd_stats: struct { allocator: Allocator, result: api.Error!api.CrowdStats = undefined },
        cloth_stats: struct { allocator: Allocator, result: api.Error!api.ClothStats = undefined },
        animation_states: struct { allocator: Allocator, request: api.AnimationStatesRequest, result: api.Error!api.AnimationStatesReport = undefined },
        animation_graph: struct { allocator: Allocator, request: api.AnimationGraphRequest, result: api.Error!api.AnimationGraphResult = undefined },
        limb_stats: struct { allocator: Allocator, result: api.Error!api.LimbStats = undefined },
        check_creature: struct { allocator: Allocator, request: api.CreatureRequest, result: api.Error!api.CreatureResult = undefined },
        nav_report: struct { allocator: Allocator, request: api.NavReportRequest, result: api.Error!api.NavReport = undefined },
        nav_route: struct { allocator: Allocator, request: api.NavRouteRequest, result: api.Error!api.NavRoute = undefined },
        ragdoll_stats: struct { allocator: Allocator, result: api.Error!api.RagdollStats = undefined },
        pose_bones: struct { allocator: Allocator, request: api.PoseBonesRequest, result: api.Error!api.PoseBonesReport = undefined },
        blend_shapes: struct { allocator: Allocator, request: api.BlendShapesRequest, result: api.Error!api.BlendShapesReport = undefined },
        borrow_clips: struct { allocator: Allocator, request: api.BorrowClipsRequest, result: api.Error!api.BorrowClipsReport = undefined },
        make_body: struct { allocator: Allocator, request: api.MakeBodyRequest, result: api.Error!api.BodyReport = undefined },
        get_body: struct { allocator: Allocator, request: api.GetBodyRequest, result: api.Error!api.BodyReport = undefined },
        crowd_spawn: struct { request: api.CrowdSpawnRequest, result: api.Error!api.CrowdSpawnResult = undefined },
        crowd_damage: struct { request: api.CrowdDamageRequest, result: api.Error!api.CrowdDamageResult = undefined },
        crowd_query: struct { allocator: Allocator, request: api.CrowdQueryRequest, result: api.Error!api.CrowdQueryResult = undefined },
        apply_prefab: struct { allocator: Allocator, request: api.ApplyPrefabRequest, result: api.Error!api.AppliedPrefab = undefined },
        revert_overrides: struct { request: api.RevertOverridesRequest, result: api.Error!void = undefined },
        transform: struct { request: api.TransformRequest, result: api.Error!void = undefined },
        select: struct { request: api.SelectRequest, result: api.Error!void = undefined },
        get_selection: struct { allocator: Allocator, result: api.Error!api.SelectionResult = undefined },
        get_debug_draw: struct { result: api.Error!api.DebugDraw = undefined },
        set_debug_draw: struct { request: api.DebugDrawRequest, result: api.Error!api.DebugDraw = undefined },
        debug_view: struct { change: ?api.DebugView, result: api.Error!api.DebugView = undefined },
        // Checkpoint history (docs/HISTORY.md). Each result owns an arena made
        // with the caller's allocator, so it survives the hop like every other.
        history: struct { allocator: Allocator, options: api.HistoryOptions, result: api.HistoryError!api.HistoryLog = undefined },
        start_history: struct { allocator: Allocator, result: api.HistoryError!api.CheckpointResult = undefined },
        plan_rollback: struct { allocator: Allocator, id: []const u8, result: api.HistoryError!api.RollbackPlan = undefined },
        rollback: struct { allocator: Allocator, request: api.RollbackRequest, result: api.HistoryError!api.RollbackResult = undefined },
        return_to_latest: struct { allocator: Allocator, choices: api.RollbackChoices, result: api.HistoryError!api.RollbackResult = undefined },
        save_version: struct { allocator: Allocator, request: api.SaveVersionRequest, result: api.HistoryError![]u8 = undefined },
        list_versions: struct { allocator: Allocator, result: api.HistoryError!api.VersionList = undefined },
        delete_version: struct { allocator: Allocator, name: []const u8, result: api.HistoryError!void = undefined },
        fork: struct { allocator: Allocator, request: api.ForkRequest, result: api.HistoryError![]u8 = undefined },
        list_forks: struct { allocator: Allocator, result: api.HistoryError!api.ForkList = undefined },
        plan_switch: struct { allocator: Allocator, fork: []const u8, result: api.HistoryError!api.RollbackPlan = undefined },
        switch_to: struct { allocator: Allocator, request: api.SwitchRequest, result: api.HistoryError!api.SwitchResult = undefined },
        make_main_line: struct { allocator: Allocator, fork: []const u8, result: api.HistoryError!api.MakeMainLineResult = undefined },
        keep_both: struct { allocator: Allocator, fork: []const u8, result: api.HistoryError!api.KeepBothResult = undefined },
        compare: struct { allocator: Allocator, request: api.CompareRequest, result: api.HistoryError!api.Comparison = undefined },
        list_aside: struct { allocator: Allocator, result: api.HistoryError!api.AsideList = undefined },
        restore_aside: struct { allocator: Allocator, id: []const u8, result: api.HistoryError!api.RestoreResult = undefined },
        delete_aside: struct { allocator: Allocator, id: []const u8, result: api.HistoryError!api.DeletedAside = undefined },
        eval: struct { allocator: Allocator, request: api.EvalRequest, result: api.Error!api.EvalResult = undefined },
        run_lua: struct { allocator: Allocator, request: api.RunLuaRequest, result: api.Error!api.RunLuaResult = undefined },
        // Publishing. `uploadRelease` and `connectItch` are deliberately
        // NOT here: they reach outside the machine (itch.io, the person's
        // browser and account) and are the person's, so no other thread (the
        // MCP listener) may reach them — a proxy table without them answers
        // `NotSupported` from `api.Ops.VTable`'s default.
        get_publish_settings: struct { allocator: Allocator, result: api.Error![]u8 = undefined },
        set_publish_settings: struct { json: []const u8, result: api.Error!void = undefined },
        plan_publish: struct { allocator: Allocator, request: api.PublishRequest, result: api.PublishError!api.PublishPlan = undefined },
        publish: struct { allocator: Allocator, request: api.PublishRequest, result: api.PublishError!api.PublishReport = undefined },
        // Packages and project tools.
        list_packages: struct { allocator: Allocator, result: api.Error!api.PackageList = undefined },
        add_package: struct { allocator: Allocator, request: api.AddPackageRequest, result: api.PackageError!api.PackageChange = undefined },
        update_package: struct { allocator: Allocator, request: api.UpdatePackageRequest, result: api.PackageError!api.PackageChange = undefined },
        remove_package: struct { allocator: Allocator, request: api.RemovePackageRequest, result: api.PackageError!api.PackageChange = undefined },
        list_project_tools: struct { allocator: Allocator, result: api.Error!api.ProjectToolList = undefined },
        call_project_tool: struct { allocator: Allocator, request: api.CallProjectToolRequest, result: api.Error!api.ProjectToolResult = undefined },
        // The procedural worlds (docs/PROCGEN.md).
        planet_stats: struct { allocator: Allocator, request: api.PlanetStatsRequest, result: api.Error![]api.PlanetStats = undefined },
        regenerate_region: struct { request: api.RegenerateRegionRequest, result: api.Error!api.RegenerateResult = undefined },
        edit_planet: struct { request: api.EditPlanetRequest, result: api.Error!api.EditPlanetResult = undefined },
    };

    pub fn init(io: std.Io, direct: api.Ops) Mailbox {
        return .{ .io = io, .direct = direct };
    }

    /// The proxy interface for other threads. Valid while the mailbox lives.
    pub fn ops(self: *Mailbox) api.Ops {
        return .{ .ctx = self, .vtable = &proxy_vtable };
    }

    /// Owner thread: execute every queued request and wake its caller. Returns how
    /// many ran. Never blocks.
    pub fn pump(self: *Mailbox) usize {
        self.mutex.lockUncancelable(self.io);
        const batch = self.head;
        self.head = null;
        self.tail = null;
        self.mutex.unlock(self.io);

        var ran: usize = 0;
        var current = batch;
        while (current) |request| {
            current = request.next;
            if (self.deferrer) |deferrer| {
                if (deferrer.take(deferrer.ctx, request)) {
                    ran += 1;
                    continue;
                }
            }
            self.running_tag.store(@as(u16, @backingInt(std.meta.activeTag(request.call))) + 1, .release);
            self.execute(request);
            self.running_tag.store(0, .release);
            ran += 1;
            self.mutex.lockUncancelable(self.io);
            request.done = true;
            self.pending -= 1;
            self.executed += 1;
            self.completed.broadcast(self.io);
            self.mutex.unlock(self.io);
        }
        return ran;
    }

    /// Owner thread: block until at least one request is queued, then `pump`.
    /// Headless hosts loop on this; `wake` breaks the wait without a request.
    pub fn pumpBlocking(self: *Mailbox) usize {
        self.mutex.lockUncancelable(self.io);
        while (self.head == null and !self.woken and !self.closed) self.queued.waitUncancelable(self.io, &self.mutex);
        self.woken = false;
        self.mutex.unlock(self.io);
        return self.pump();
    }

    /// Owner thread: wait for a request, a `wake`, or `milliseconds`,
    /// whichever comes first, and run nothing (the host's `pump` does). How a
    /// host that also draws waits for its next frame without leaving a call
    /// waiting for it.
    pub fn waitFor(self: *Mailbox, milliseconds: u32) void {
        if (milliseconds == 0) return;
        const deadline = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(milliseconds), .clock = .awake } }).toDeadline(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.head == null and !self.woken and !self.closed) {
            self.queued.waitTimeout(self.io, &self.mutex, deadline) catch break;
        }
        self.woken = false;
    }

    /// The name of the call the owner thread is executing right now (its
    /// `Call` tag, which is the tool's name); null between calls. Any thread.
    pub fn running(self: *const Mailbox) ?[]const u8 {
        const tag = self.running_tag.load(.acquire);
        if (tag == 0) return null;
        const call: std.meta.Tag(Call) = @fromBackingInt(@intCast(tag - 1));
        return @tagName(call);
    }

    /// Break a `pumpBlocking` wait (shutdown).
    pub fn wake(self: *Mailbox) void {
        self.mutex.lockUncancelable(self.io);
        self.woken = true;
        self.queued.signal(self.io);
        self.mutex.unlock(self.io);
    }

    /// Shut the mailbox: every queued request and every later `submit` fails with
    /// `error.NotSupported` instead of waiting for a pump that will never come.
    /// Call it before joining the threads that hold the proxy.
    pub fn close(self: *Mailbox) void {
        // The calls taken to answer later first (on the owner thread, as
        // every host closes): their callers wait like the queued ones.
        if (self.deferrer) |deferrer| deferrer.close(deferrer.ctx);
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        var current = self.head;
        self.head = null;
        self.tail = null;
        while (current) |request| {
            current = request.next;
            failRequest(request);
            request.done = true;
            self.pending -= 1;
        }
        self.completed.broadcast(self.io);
        self.queued.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    /// Owner thread: answer a call the deferrer took, its result written.
    pub fn answer(self: *Mailbox, request: *Request) void {
        self.mutex.lockUncancelable(self.io);
        request.done = true;
        self.pending -= 1;
        self.executed += 1;
        self.completed.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    /// Owner thread: put calls the deferrer took (and held) back at the front
    /// of the queue, in their order, to run at the next `pump` as if they had
    /// just come. Still pending: they were never answered.
    pub fn requeue(self: *Mailbox, requests: []const *Request) void {
        if (requests.len == 0) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) {
            for (requests) |request| {
                failRequest(request);
                request.done = true;
                self.pending -= 1;
            }
            self.completed.broadcast(self.io);
            return;
        }
        var index = requests.len;
        while (index > 0) {
            index -= 1;
            const request = requests[index];
            request.next = self.head;
            self.head = request;
            if (self.tail == null) self.tail = request;
        }
        self.queued.signal(self.io);
    }

    /// Owner thread: fail a call the deferrer took, as `close` fails one.
    pub fn fail(self: *Mailbox, request: *Request) void {
        failRequest(request);
        self.answer(request);
    }

    fn failRequest(request: *Request) void {
        switch (request.call) {
            .get_play_state => |*call| call.result = .stopped,
            inline else => |*call| call.result = error.NotSupported,
        }
    }

    /// Caller thread: queue the request and block until the owner has run it.
    pub fn submit(self: *Mailbox, request: *Request) void {
        self.mutex.lockUncancelable(self.io);
        if (self.closed) {
            failRequest(request);
            request.done = true;
            self.mutex.unlock(self.io);
            return;
        }
        request.done = false;
        request.next = null;
        request.heard = old_name.listening();
        if (self.tail) |tail| tail.next = request else self.head = request;
        self.tail = request;
        self.pending += 1;
        self.queued.signal(self.io);
        while (!request.done) self.completed.waitUncancelable(self.io, &self.mutex);
        self.mutex.unlock(self.io);
    }

    fn execute(self: *Mailbox, request: *Request) void {
        const before = old_name.listen(request.heard);
        defer _ = old_name.listen(before);
        switch (request.call) {
            .list_entities => |*call| call.result = self.direct.listEntities(call.allocator),
            .get_entity => |*call| call.result = self.direct.getEntity(call.allocator, call.entity),
            .spawn => |*call| call.result = self.direct.spawn(call.request),
            .set_component => |*call| call.result = self.direct.setComponent(call.request),
            .remove_component => |*call| call.result = self.direct.removeComponent(call.entity, call.component),
            .rename => |*call| call.result = self.direct.rename(call.entity, call.name),
            .destroy => |*call| call.result = self.direct.destroy(call.entity),
            .load_scene => |*call| call.result = self.direct.loadScene(call.path),
            .save_scene => |*call| call.result = self.direct.saveScene(call.path),
            .scene_json => |*call| call.result = self.direct.sceneJson(call.allocator),
            .load_scene_with => |*call| call.result = self.direct.loadSceneWith(call.request),
            .list_scenes => |*call| call.result = self.direct.listScenes(call.allocator),
            .create_scene => |*call| call.result = self.direct.createScene(call.path),
            .duplicate_scene => |*call| call.result = self.direct.duplicateScene(call.request),
            .rename_scene => |*call| call.result = self.direct.renameScene(call.allocator, call.request),
            .delete_scene => |*call| call.result = self.direct.deleteScene(call.request),
            .set_start_scene => |*call| call.result = self.direct.setStartScene(call.path),
            .set_active_scene => |*call| call.result = self.direct.setActiveScene(call.path),
            .screenshot => |*call| call.result = self.direct.screenshot(call.request),
            .capture => |*call| call.result = self.direct.capture(call.allocator, call.request),
            .play_sound => |*call| call.result = self.direct.playSound(call.request),
            .play_cue => |*call| call.result = self.direct.playCue(call.allocator, call.request),
            .set_variable => |*call| call.result = self.direct.setVariable(call.request),
            .get_variables => |*call| call.result = self.direct.getVariables(call.allocator),
            .spawn_now => |*call| call.result = self.direct.spawnNow(call.entity),
            .unpack_spawner => |*call| call.result = self.direct.unpackSpawner(call.entity),
            .set_bus_volume => |*call| call.result = self.direct.setBusVolume(call.request),
            .get_buses => |*call| call.result = self.direct.getBuses(call.allocator),
            .show_screen => |*call| call.result = self.direct.showScreen(call.request),
            .hide_screen => |*call| call.result = self.direct.hideScreen(call.request),
            .get_screens => |*call| call.result = self.direct.getScreens(call.allocator),
            .screen_layout => |*call| call.result = self.direct.screenLayout(call.allocator, call.request),
            .screen_check => |*call| call.result = self.direct.screenCheck(call.allocator, call.request),
            .get_theme => |*call| call.result = self.direct.getTheme(call.allocator),
            .list_fonts => |*call| call.result = self.direct.listFonts(call.allocator),
            .get_window_settings => |*call| call.result = self.direct.getWindowSettings(call.allocator),
            .get_physics_settings => |*call| call.result = self.direct.getPhysicsSettings(call.allocator),
            .get_audio_settings => |*call| call.result = self.direct.getAudioSettings(call.allocator),
            .get_rendering_settings => |*call| call.result = self.direct.getRenderingSettings(call.allocator),
            .get_metadata_settings => |*call| call.result = self.direct.getMetadataSettings(call.allocator),
            .set_window_settings => |*call| call.result = self.direct.setWindowSettings(call.json),
            .set_physics_settings => |*call| call.result = self.direct.setPhysicsSettings(call.json),
            .set_audio_settings => |*call| call.result = self.direct.setAudioSettings(call.json),
            .set_rendering_settings => |*call| call.result = self.direct.setRenderingSettings(call.json),
            .get_snap_settings => |*call| call.result = self.direct.getSnapSettings(call.allocator),
            .set_snap_settings => |*call| call.result = self.direct.setSnapSettings(call.json),
            .get_environment => |*call| call.result = self.direct.getEnvironment(call.allocator),
            .set_environment => |*call| call.result = self.direct.setEnvironment(call.json),
            .get_art_style => |*call| call.result = self.direct.getArtStyle(call.allocator),
            .edit_trail => |*call| call.result = self.direct.editTrail(call.allocator, call.request),
            .set_art_style => |*call| call.result = self.direct.setArtStyle(call.allocator, call.request),
            .list_camera_bookmarks => |*call| call.result = self.direct.listCameraBookmarks(call.allocator),
            .set_camera_bookmark => |*call| call.result = self.direct.setCameraBookmark(call.json),
            .delete_camera_bookmark => |*call| call.result = self.direct.deleteCameraBookmark(call.key),
            .list_tag_colors => |*call| call.result = self.direct.listTagColors(call.allocator),
            .set_tag_color => |*call| call.result = self.direct.setTagColor(call.request),
            .set_metadata_settings => |*call| call.result = self.direct.setMetadataSettings(call.json),
            .set_theme => |*call| call.result = self.direct.setTheme(call.request),
            .get_strings => |*call| call.result = self.direct.getStrings(call.allocator, call.language),
            .set_string => |*call| call.result = self.direct.setString(call.request),
            .get_input_map => |*call| call.result = self.direct.getInputMap(call.allocator),
            .get_input_contexts => |*call| call.result = self.direct.getInputContexts(call.allocator),
            .set_input_map => |*call| call.result = self.direct.setInputMap(call.request),
            .save_game => |*call| call.result = self.direct.saveGame(call.request),
            .load_game => |*call| call.result = self.direct.loadGame(call.slot),
            .list_saves => |*call| call.result = self.direct.listSaves(call.allocator),
            .delete_save => |*call| call.result = self.direct.deleteSave(call.slot),
            .get_progress => |*call| call.result = self.direct.getProgress(call.allocator),
            .reset_progress => |*call| call.result = self.direct.resetProgress(),
            .start_level => |*call| call.result = self.direct.startLevel(call.level),
            .import_asset => |*call| call.result = self.direct.importAsset(call.allocator, call.request),
            .list_assets => |*call| call.result = self.direct.listAssets(call.allocator),
            .remove_asset => |*call| call.result = self.direct.removeAsset(call.request),
            .remove_file => |*call| call.result = self.direct.removeFile(call.allocator, call.request),
            .import_assets => |*call| call.result = self.direct.importAssets(call.allocator, call.request),
            .fetch_asset => |*call| call.result = self.direct.fetchAsset(call.allocator, call.request),
            .credit_asset => |*call| call.result = self.direct.creditAsset(call.request),
            .tripo_check => |*call| call.result = self.direct.tripoCheck(call.allocator, call.request),
            .tripo_generate => |*call| call.result = self.direct.tripoGenerate(call.allocator, call.request),
            .tripo_poll => |*call| call.result = self.direct.tripoPoll(call.allocator, call.request),
            .tripo_download => |*call| call.result = self.direct.tripoDownload(call.allocator, call.request),
            .tripo_import => |*call| call.result = self.direct.tripoImport(call.allocator, call.request),
            .tripo_clean => |*call| call.result = self.direct.tripoClean(call.allocator, call.request),
            .tripo_jobs => |*call| call.result = self.direct.tripoJobs(call.allocator),
            .make_sound => |*call| call.result = self.direct.makeSound(call.allocator, call.request),
            .make_music => |*call| call.result = self.direct.makeMusic(call.allocator, call.request),
            .aim => |*call| call.result = self.direct.aim(call.request),
            .place => |*call| call.result = self.direct.place(call.allocator, call.request),
            .copies => |*call| call.result = self.direct.copies(call.allocator, call.request),
            .play_look => |*call| call.result = self.direct.playLook(call.allocator, call.request),
            .get_entities => |*call| call.result = self.direct.getEntities(call.allocator, call.request),
            .edit_entities => |*call| call.result = self.direct.editEntities(call.allocator, call.request),
            .make_texture => |*call| call.result = self.direct.makeTexture(call.allocator, call.request),
            .get_timeline => |*call| call.result = self.direct.getTimeline(call.allocator, call.request),
            .set_timeline => |*call| call.result = self.direct.setTimeline(call.allocator, call.request),
            .timeline_strip => |*call| call.result = self.direct.timelineStrip(call.allocator, call.request),
            .play_timeline => |*call| call.result = self.direct.playTimeline(call.allocator, call.request),
            .effects => |*call| call.result = self.direct.effects(call.allocator, call.request),
            .make_effect => |*call| call.result = self.direct.makeEffect(call.allocator, call.request),
            .effect_strip => |*call| call.result = self.direct.effectStrip(call.allocator, call.request),
            .bake_effect => |*call| call.result = self.direct.bakeEffect(call.allocator, call.request),
            .lane_new => |*call| call.result = self.direct.laneNew(call.allocator, call.request),
            .lane_ls => |*call| call.result = self.direct.laneLs(call.allocator),
            .lane_stop => |*call| call.result = self.direct.laneStop(call.allocator, call.name),
            .lane_rm => |*call| call.result = self.direct.laneRm(call.allocator, call.request),
            .lane_keep => |*call| call.result = self.direct.laneKeep(call.allocator, call.request),
            .merge_lane => |*call| call.result = self.direct.mergeLane(call.allocator, call.request),
            .set_play_state => |*call| call.result = self.direct.setPlayState(call.state),
            .get_play_state => |*call| call.result = self.direct.getPlayState(),
            .step => |*call| call.result = self.direct.step(call.frames),
            .set_time_controls => |*call| call.result = self.direct.setTimeControls(call.request),
            .play_from_here => |*call| call.result = self.direct.playFromHere(call.request),
            .restart_from_checkpoint => |*call| call.result = self.direct.restartFromCheckpoint(),
            .logs => |*call| call.result = self.direct.logs(call.allocator, call.max),
            .check => |*call| call.result = self.direct.check(call.allocator),
            .checkpoint => |*call| call.result = self.direct.checkpoint(call.allocator, call.request),
            .list_play_changes => |*call| call.result = self.direct.listPlayChanges(call.allocator),
            .keep_play_changes => |*call| call.result = self.direct.keepPlayChanges(call.allocator),
            .write_publish_workflow => |*call| call.result = self.direct.writePublishWorkflow(call.allocator, call.request),
            .write_agent_files => |*call| call.result = self.direct.writeAgentFiles(),
            .build_native => |*call| call.result = self.direct.buildNative(call.allocator, call.request),
            .blender_status => |*call| call.result = self.direct.blenderStatusWith(call.allocator, call.request),
            .setup_blender => |*call| call.result = self.direct.setupBlender(call.allocator, call.request),
            .blender_run => |*call| call.result = self.direct.blenderRun(call.allocator, call.request),
            .blender_render => |*call| call.result = self.direct.blenderRender(call.allocator, call.request),
            .blender_export => |*call| call.result = self.direct.blenderExport(call.allocator, call.request),
            .art_check => |*call| call.result = self.direct.artCheck(call.allocator, call.kind, call.request),
            .discard_play_changes => |*call| call.result = self.direct.discardPlayChanges(),
            .schema => |*call| call.result = self.direct.schema(call.allocator, call.component),
            .how_to => |*call| call.result = self.direct.howTo(call.allocator, call.request),
            .inject_input => |*call| call.result = self.direct.injectInput(call.request),
            .rumble => |*call| call.result = self.direct.rumble(call.request),
            .controllers => |*call| call.result = self.direct.controllers(call.allocator, call.request),
            .player_settings => |*call| call.result = self.direct.playerSettings(call.allocator, call.request),
            .subtitles => |*call| call.result = self.direct.subtitles(call.allocator, call.request),
            .check_colorblind => |*call| call.result = self.direct.checkColorblind(call.allocator, call.request),
            .get_state => |*call| call.result = self.direct.getState(call.allocator, call.request),
            .events => |*call| call.result = self.direct.events(call.allocator, call.filter),
            .probe_pixels => |*call| call.result = self.direct.probePixels(call.request),
            .run_tests => |*call| call.result = self.direct.runTests(call.allocator, call.request),
            .bench => |*call| call.result = self.direct.bench(call.allocator, call.request),
            .snapshot => |*call| call.result = self.direct.snapshot(call.request),
            .load_snapshot => |*call| call.result = self.direct.loadSnapshot(call.name),
            .replay => |*call| call.result = self.direct.replay(call.allocator, call.request),
            .list_snapshots => |*call| call.result = self.direct.listSnapshots(call.allocator),
            .list_replays => |*call| call.result = self.direct.listReplays(call.allocator),
            .get_timings => |*call| call.result = self.direct.getTimings(call.allocator),
            .net_simulate => |*call| call.result = self.direct.netSimulate(call.allocator, call.request),
            .net_status => |*call| call.result = self.direct.netStatus(call.allocator),
            .judged_shots => |*call| call.result = self.direct.judgedShots(call.allocator, call.request),
            .who_is_told => |*call| call.result = self.direct.whoIsTold(call.allocator, call.request),
            .allow_game_network => |*call| call.result = self.direct.allowGameNetwork(call.allocator, call.request),
            .set_agent_model => |*call| call.result = self.direct.setAgentModel(call.allocator, call.request),
            .fighter_frames => |*call| call.result = self.direct.fighterFrames(call.allocator, call.request),
            .bake_vat => |*call| call.result = self.direct.bakeVat(call.allocator, call.request),
            .render_asset => |*call| call.result = self.direct.renderAsset(call.allocator, call.request),
            .get_perf => |*call| call.result = self.direct.getPerf(call.allocator),
            .perf_report => |*call| call.result = self.direct.perfReport(call.allocator, call.request),
            .memory_report => |*call| call.result = self.direct.memoryReport(call.allocator, call.request),
            .get_perf_settings => |*call| call.result = self.direct.getPerfSettings(call.allocator),
            .set_perf_settings => |*call| call.result = self.direct.setPerfSettings(call.json),
            .get_net_settings => |*call| call.result = self.direct.getNetSettings(call.allocator),
            .set_net_settings => |*call| call.result = self.direct.setNetSettings(call.json),
            .get_signing => |*call| call.result = self.direct.getSigning(call.allocator),
            .set_signing => |*call| call.result = self.direct.setSigning(call.json),
            .test_signing => |*call| call.result = self.direct.testSigning(call.allocator),
            .check_engine_update => |*call| call.result = self.direct.checkEngineUpdate(call.allocator),
            .apply_engine_update => |*call| call.result = self.direct.applyEngineUpdate(call.allocator),
            .rollback_engine_update => |*call| call.result = self.direct.rollbackEngineUpdate(call.allocator),
            .set_update_channel => |*call| call.result = self.direct.setUpdateChannel(call.allocator, call.channel),
            .list_engines => |*call| call.result = self.direct.listEngines(call.allocator),
            .fetch_engine => |*call| call.result = self.direct.fetchEngine(call.allocator, call.version),
            .keep_engine => |*call| call.result = self.direct.keepEngine(call.allocator),
            .upgrade_project => |*call| call.result = self.direct.upgradeProject(call.allocator, call.request),
            .behaviour => |*call| call.result = self.direct.behaviour(call.allocator, call.request),
            .sample_saves => |*call| call.result = self.direct.sampleSaves(call.allocator, call.request),
            .reparent => |*call| call.result = self.direct.reparent(call.request),
            .duplicate => |*call| call.result = self.direct.duplicate(call.allocator, call.entities),
            .list_prefabs => |*call| call.result = self.direct.listPrefabs(call.allocator),
            .make_prefab => |*call| call.result = self.direct.makePrefab(call.allocator, call.request),
            .instantiate => |*call| call.result = self.direct.instantiate(call.request),
            .make_ragdoll => |*call| call.result = self.direct.makeRagdoll(call.request),
            .break_now => |*call| call.result = self.direct.breakNow(call.entity),
            .ragdoll_pose => |*call| call.result = self.direct.ragdollPose(call.request),
            .crowd_stats => |*call| call.result = self.direct.crowdStats(call.allocator),
            .cloth_stats => |*call| call.result = self.direct.clothStats(call.allocator),
            .animation_states => |*call| call.result = self.direct.animationStates(call.allocator, call.request),
            .animation_graph => |*call| call.result = self.direct.animationGraph(call.allocator, call.request),
            .limb_stats => |*call| call.result = self.direct.limbStats(call.allocator),
            .check_creature => |*call| call.result = self.direct.checkCreature(call.allocator, call.request),
            .nav_report => |*call| call.result = self.direct.navReport(call.allocator, call.request),
            .nav_route => |*call| call.result = self.direct.navRoute(call.allocator, call.request),
            .ragdoll_stats => |*call| call.result = self.direct.ragdollStats(call.allocator),
            .pose_bones => |*call| call.result = self.direct.poseBones(call.allocator, call.request),
            .blend_shapes => |*call| call.result = self.direct.blendShapes(call.allocator, call.request),
            .borrow_clips => |*call| call.result = self.direct.borrowClips(call.allocator, call.request),
            .make_body => |*call| call.result = self.direct.makeBody(call.allocator, call.request),
            .get_body => |*call| call.result = self.direct.getBody(call.allocator, call.request),
            .crowd_spawn => |*call| call.result = self.direct.crowdSpawn(call.request),
            .crowd_damage => |*call| call.result = self.direct.crowdDamage(call.request),
            .crowd_query => |*call| call.result = self.direct.crowdQuery(call.allocator, call.request),
            .apply_prefab => |*call| call.result = self.direct.applyPrefab(call.allocator, call.request),
            .revert_overrides => |*call| call.result = self.direct.revertOverrides(call.request),
            .transform => |*call| call.result = self.direct.transform(call.request),
            .select => |*call| call.result = self.direct.select(call.request),
            .get_selection => |*call| call.result = self.direct.getSelection(call.allocator),
            .get_debug_draw => |*call| call.result = self.direct.getDebugDraw(),
            .set_debug_draw => |*call| call.result = self.direct.setDebugDraw(call.request),
            .debug_view => |*call| call.result = self.direct.debugView(call.change),
            .history => |*call| call.result = self.direct.history(call.allocator, call.options),
            .start_history => |*call| call.result = self.direct.startHistory(call.allocator),
            .plan_rollback => |*call| call.result = self.direct.planRollback(call.allocator, call.id),
            .rollback => |*call| call.result = self.direct.rollback(call.allocator, call.request),
            .return_to_latest => |*call| call.result = self.direct.returnToLatest(call.allocator, call.choices),
            .save_version => |*call| call.result = self.direct.saveVersion(call.allocator, call.request),
            .list_versions => |*call| call.result = self.direct.listVersions(call.allocator),
            .delete_version => |*call| call.result = self.direct.deleteVersion(call.allocator, call.name),
            .fork => |*call| call.result = self.direct.fork(call.allocator, call.request),
            .list_forks => |*call| call.result = self.direct.listForks(call.allocator),
            .plan_switch => |*call| call.result = self.direct.planSwitch(call.allocator, call.fork),
            .switch_to => |*call| call.result = self.direct.switchTo(call.allocator, call.request),
            .make_main_line => |*call| call.result = self.direct.makeMainLine(call.allocator, call.fork),
            .keep_both => |*call| call.result = self.direct.keepBoth(call.allocator, call.fork),
            .compare => |*call| call.result = self.direct.compare(call.allocator, call.request),
            .list_aside => |*call| call.result = self.direct.listAside(call.allocator),
            .restore_aside => |*call| call.result = self.direct.restoreAside(call.allocator, call.id),
            .delete_aside => |*call| call.result = self.direct.deleteAside(call.allocator, call.id),
            .eval => |*call| call.result = self.direct.eval(call.allocator, call.request),
            .run_lua => |*call| call.result = self.direct.runLua(call.allocator, call.request),
            .get_publish_settings => |*call| call.result = self.direct.getPublishSettings(call.allocator),
            .set_publish_settings => |*call| call.result = self.direct.setPublishSettings(call.json),
            .plan_publish => |*call| call.result = self.direct.planPublish(call.allocator, call.request),
            .publish => |*call| call.result = self.direct.publish(call.allocator, call.request),
            .list_packages => |*call| call.result = self.direct.listPackages(call.allocator),
            .add_package => |*call| call.result = self.direct.addPackage(call.allocator, call.request),
            .update_package => |*call| call.result = self.direct.updatePackage(call.allocator, call.request),
            .remove_package => |*call| call.result = self.direct.removePackage(call.allocator, call.request),
            .list_project_tools => |*call| call.result = self.direct.listProjectTools(call.allocator),
            .call_project_tool => |*call| call.result = self.direct.callProjectTool(call.allocator, call.request),
            .planet_stats => |*call| call.result = self.direct.planetStats(call.allocator, call.request),
            .regenerate_region => |*call| call.result = self.direct.regenerateRegion(call.request),
            .edit_planet => |*call| call.result = self.direct.editPlanet(call.request),
        }
    }

    const proxy_vtable = api.Ops.VTable{
        .listEntities = proxyListEntities,
        .getEntity = proxyGetEntity,
        .spawn = proxySpawn,
        .setComponent = proxySetComponent,
        .removeComponent = proxyRemoveComponent,
        .rename = proxyRename,
        .destroy = proxyDestroy,
        .loadScene = proxyLoadScene,
        .saveScene = proxySaveScene,
        .sceneJson = proxySceneJson,
        .loadSceneWith = proxyLoadSceneWith,
        .listScenes = proxyListScenes,
        .createScene = proxyCreateScene,
        .duplicateScene = proxyDuplicateScene,
        .renameScene = proxyRenameScene,
        .deleteScene = proxyDeleteScene,
        .setStartScene = proxySetStartScene,
        .setActiveScene = proxySetActiveScene,
        .screenshot = proxyScreenshot,
        .capture = proxyCapture,
        .playSound = proxyPlaySound,
        .playCue = proxyPlayCue,
        .setVariable = proxySetVariable,
        .getVariables = proxyGetVariables,
        .spawnNow = proxySpawnNow,
        .unpackSpawner = proxyUnpackSpawner,
        .setBusVolume = proxySetBusVolume,
        .getBuses = proxyGetBuses,
        .showScreen = proxyShowScreen,
        .hideScreen = proxyHideScreen,
        .getScreens = proxyGetScreens,
        .screenLayout = proxyScreenLayout,
        .screenCheck = proxyScreenCheck,
        .getTheme = proxyGetTheme,
        .listFonts = proxyListFonts,
        .getWindowSettings = proxyGetWindowSettings,
        .getPhysicsSettings = proxyGetPhysicsSettings,
        .getAudioSettings = proxyGetAudioSettings,
        .getRenderingSettings = proxyGetRenderingSettings,
        .getMetadataSettings = proxyGetMetadataSettings,
        .setWindowSettings = proxySetWindowSettings,
        .setPhysicsSettings = proxySetPhysicsSettings,
        .setAudioSettings = proxySetAudioSettings,
        .setRenderingSettings = proxySetRenderingSettings,
        .getSnapSettings = proxyGetSnapSettings,
        .setSnapSettings = proxySetSnapSettings,
        .getEnvironment = proxyGetEnvironment,
        .setEnvironment = proxySetEnvironment,
        .getArtStyle = proxyGetArtStyle,
        .editTrail = proxyEditTrail,
        .setArtStyle = proxySetArtStyle,
        .listCameraBookmarks = proxyListCameraBookmarks,
        .setCameraBookmark = proxySetCameraBookmark,
        .deleteCameraBookmark = proxyDeleteCameraBookmark,
        .listTagColors = proxyListTagColors,
        .setTagColor = proxySetTagColor,
        .setMetadataSettings = proxySetMetadataSettings,
        .setTheme = proxySetTheme,
        .getStrings = proxyGetStrings,
        .setString = proxySetString,
        .getInputMap = proxyGetInputMap,
        .getInputContexts = proxyGetInputContexts,
        .setInputMap = proxySetInputMap,
        .saveGame = proxySaveGame,
        .loadGame = proxyLoadGame,
        .listSaves = proxyListSaves,
        .deleteSave = proxyDeleteSave,
        .getProgress = proxyGetProgress,
        .resetProgress = proxyResetProgress,
        .startLevel = proxyStartLevel,
        .importAsset = proxyImportAsset,
        .listAssets = proxyListAssets,
        .removeAsset = proxyRemoveAsset,
        .removeFile = proxyRemoveFile,
        .importAssets = proxyImportAssets,
        .fetchAsset = proxyFetchAsset,
        .creditAsset = proxyCreditAsset,
        .tripoCheck = proxyTripoCheck,
        .tripoGenerate = proxyTripoGenerate,
        .tripoPoll = proxyTripoPoll,
        .tripoDownload = proxyTripoDownload,
        .tripoImport = proxyTripoImport,
        .tripoClean = proxyTripoClean,
        .tripoJobs = proxyTripoJobs,
        .makeSound = proxyMakeSound,
        .makeMusic = proxyMakeMusic,
        .aim = proxyAim,
        .place = proxyPlace,
        .copies = proxyCopies,
        .playLook = proxyPlayLook,
        .getEntities = proxyGetEntities,
        .editEntities = proxyEditEntities,
        .makeTexture = proxyMakeTexture,
        .getTimeline = proxyGetTimeline,
        .setTimeline = proxySetTimeline,
        .timelineStrip = proxyTimelineStrip,
        .playTimeline = proxyPlayTimeline,
        .effects = proxyEffects,
        .makeEffect = proxyMakeEffect,
        .effectStrip = proxyEffectStrip,
        .bakeEffect = proxyBakeEffect,
        .laneNew = proxyLaneNew,
        .laneLs = proxyLaneLs,
        .laneStop = proxyLaneStop,
        .laneRm = proxyLaneRm,
        .laneKeep = proxyLaneKeep,
        .mergeLane = proxyMergeLane,
        .setPlayState = proxySetPlayState,
        .getPlayState = proxyGetPlayState,
        .step = proxyStep,
        .setTimeControls = proxySetTimeControls,
        .playFromHere = proxyPlayFromHere,
        .restartFromCheckpoint = proxyRestartFromCheckpoint,
        .logs = proxyLogs,
        .check = proxyCheck,
        .checkpoint = proxyCheckpoint,
        .listPlayChanges = proxyListPlayChanges,
        .keepPlayChanges = proxyKeepPlayChanges,
        .writePublishWorkflow = proxyWritePublishWorkflow,
        .writeAgentFiles = proxyWriteAgentFiles,
        .buildNative = proxyBuildNative,
        .blenderStatus = proxyBlenderStatus,
        .setupBlender = proxySetupBlender,
        .blenderRun = proxyBlenderRun,
        .blenderRender = proxyBlenderRender,
        .blenderExport = proxyBlenderExport,
        .blenderStages = proxyBlenderStages,
        .artCheck = proxyArtCheck,
        .discardPlayChanges = proxyDiscardPlayChanges,
        .schema = proxySchema,
        .howTo = proxyHowTo,
        .injectInput = proxyInjectInput,
        .rumble = proxyRumble,
        .controllers = proxyControllers,
        .playerSettings = proxyPlayerSettings,
        .subtitles = proxySubtitles,
        .checkColorblind = proxyCheckColorblind,
        .getState = proxyGetState,
        .events = proxyEvents,
        .probePixels = proxyProbePixels,
        .runTests = proxyRunTests,
        .bench = proxyBench,
        .snapshot = proxySnapshot,
        .loadSnapshot = proxyLoadSnapshot,
        .replay = proxyReplay,
        .listSnapshots = proxyListSnapshots,
        .listReplays = proxyListReplays,
        .getTimings = proxyGetTimings,
        .netSimulate = proxyNetSimulate,
        .netStatus = proxyNetStatus,
        .judgedShots = proxyJudgedShots,
        .whoIsTold = proxyWhoIsTold,
        .allowGameNetwork = proxyAllowGameNetwork,
        .setAgentModel = proxySetAgentModel,
        .fighterFrames = proxyFighterFrames,
        .bakeVat = proxyBakeVat,
        .renderAsset = proxyRenderAsset,
        .getPerf = proxyGetPerf,
        .perfReport = proxyPerfReport,
        .memoryReport = proxyMemoryReport,
        .getPerfSettings = proxyGetPerfSettings,
        .setPerfSettings = proxySetPerfSettings,
        .getNetSettings = proxyGetNetSettings,
        .setNetSettings = proxySetNetSettings,
        .getSigning = proxyGetSigning,
        .setSigning = proxySetSigning,
        .testSigning = proxyTestSigning,
        .checkEngineUpdate = proxyCheckEngineUpdate,
        .applyEngineUpdate = proxyApplyEngineUpdate,
        .rollbackEngineUpdate = proxyRollbackEngineUpdate,
        .setUpdateChannel = proxySetUpdateChannel,
        .listEngines = proxyListEngines,
        .fetchEngine = proxyFetchEngine,
        .keepEngine = proxyKeepEngine,
        .upgradeProject = proxyUpgradeProject,
        .behaviour = proxyBehaviour,
        .sampleSaves = proxySampleSaves,
        .reparent = proxyReparent,
        .duplicate = proxyDuplicate,
        .listPrefabs = proxyListPrefabs,
        .makePrefab = proxyMakePrefab,
        .instantiate = proxyInstantiate,
        .makeRagdoll = proxyMakeRagdoll,
        .breakNow = proxyBreakNow,
        .ragdollPose = proxyRagdollPose,
        .crowdStats = proxyCrowdStats,
        .clothStats = proxyClothStats,
        .animationStates = proxyAnimationStates,
        .animationGraph = proxyAnimationGraph,
        .limbStats = proxyLimbStats,
        .checkCreature = proxyCheckCreature,
        .navReport = proxyNavReport,
        .navRoute = proxyNavRoute,
        .ragdollStats = proxyRagdollStats,
        .poseBones = proxyPoseBones,
        .blendShapes = proxyBlendShapes,
        .borrowClips = proxyBorrowClips,
        .makeBody = proxyMakeBody,
        .getBody = proxyGetBody,
        .crowdSpawn = proxyCrowdSpawn,
        .crowdDamage = proxyCrowdDamage,
        .crowdQuery = proxyCrowdQuery,
        .applyPrefab = proxyApplyPrefab,
        .revertOverrides = proxyRevertOverrides,
        .transform = proxyTransform,
        .select = proxySelect,
        .getSelection = proxyGetSelection,
        .getDebugDraw = proxyGetDebugDraw,
        .setDebugDraw = proxySetDebugDraw,
        .debugView = proxyDebugView,
        .history = proxyHistory,
        .startHistory = proxyStartHistory,
        .planRollback = proxyPlanRollback,
        .rollback = proxyRollback,
        .returnToLatest = proxyReturnToLatest,
        .saveVersion = proxySaveVersion,
        .listVersions = proxyListVersions,
        .deleteVersion = proxyDeleteVersion,
        .fork = proxyFork,
        .listForks = proxyListForks,
        .planSwitch = proxyPlanSwitch,
        .switchTo = proxySwitchTo,
        .makeMainLine = proxyMakeMainLine,
        .keepBoth = proxyKeepBoth,
        .compare = proxyCompare,
        .listAside = proxyListAside,
        .restoreAside = proxyRestoreAside,
        .deleteAside = proxyDeleteAside,
        .eval = proxyEval,
        .runLua = proxyRunLua,
        .getPublishSettings = proxyGetPublishSettings,
        .setPublishSettings = proxySetPublishSettings,
        .planPublish = proxyPlanPublish,
        .publish = proxyPublish,
        .listPackages = proxyListPackages,
        .addPackage = proxyAddPackage,
        .updatePackage = proxyUpdatePackage,
        .removePackage = proxyRemovePackage,
        .listProjectTools = proxyListProjectTools,
        .callProjectTool = proxyCallProjectTool,
        .planetStats = proxyPlanetStats,
        .regenerateRegion = proxyRegenerateRegion,
        .editPlanet = proxyEditPlanet,
    };

    fn from(ctx: *anyopaque) *Mailbox {
        return @ptrCast(@alignCast(ctx));
    }

    fn proxyListEntities(ctx: *anyopaque, allocator: Allocator) api.Error![]api.EntitySummary {
        var request = Request{ .call = .{ .list_entities = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_entities.result;
    }

    fn proxyGetEntity(ctx: *anyopaque, allocator: Allocator, entity: api.Entity) api.Error!api.EntityDetail {
        var request = Request{ .call = .{ .get_entity = .{ .allocator = allocator, .entity = entity } } };
        from(ctx).submit(&request);
        return request.call.get_entity.result;
    }

    fn proxySpawn(ctx: *anyopaque, spawn_request: api.SpawnRequest) api.Error!api.Entity {
        var request = Request{ .call = .{ .spawn = .{ .request = spawn_request } } };
        from(ctx).submit(&request);
        return request.call.spawn.result;
    }

    fn proxySetComponent(ctx: *anyopaque, set_request: api.SetComponentRequest) api.Error!void {
        var request = Request{ .call = .{ .set_component = .{ .request = set_request } } };
        from(ctx).submit(&request);
        return request.call.set_component.result;
    }

    fn proxyRemoveComponent(ctx: *anyopaque, entity: api.Entity, component: []const u8) api.Error!void {
        var request = Request{ .call = .{ .remove_component = .{ .entity = entity, .component = component } } };
        from(ctx).submit(&request);
        return request.call.remove_component.result;
    }

    fn proxyRename(ctx: *anyopaque, entity: api.Entity, name: []const u8) api.Error!void {
        var request = Request{ .call = .{ .rename = .{ .entity = entity, .name = name } } };
        from(ctx).submit(&request);
        return request.call.rename.result;
    }

    fn proxyDestroy(ctx: *anyopaque, entity: api.Entity) api.Error!void {
        var request = Request{ .call = .{ .destroy = .{ .entity = entity } } };
        from(ctx).submit(&request);
        return request.call.destroy.result;
    }

    fn proxyLoadScene(ctx: *anyopaque, path: []const u8) api.Error!void {
        var request = Request{ .call = .{ .load_scene = .{ .path = path } } };
        from(ctx).submit(&request);
        return request.call.load_scene.result;
    }

    fn proxySaveScene(ctx: *anyopaque, path: []const u8) api.Error!void {
        var request = Request{ .call = .{ .save_scene = .{ .path = path } } };
        from(ctx).submit(&request);
        return request.call.save_scene.result;
    }

    fn proxySceneJson(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .scene_json = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.scene_json.result;
    }

    fn proxyLoadSceneWith(ctx: *anyopaque, load: api.LoadSceneRequest) api.Error!void {
        var request = Request{ .call = .{ .load_scene_with = .{ .request = load } } };
        from(ctx).submit(&request);
        return request.call.load_scene_with.result;
    }

    fn proxyListScenes(ctx: *anyopaque, allocator: Allocator) api.Error![]api.SceneInfo {
        var request = Request{ .call = .{ .list_scenes = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_scenes.result;
    }

    fn proxyCreateScene(ctx: *anyopaque, path: []const u8) api.Error!void {
        var request = Request{ .call = .{ .create_scene = .{ .path = path } } };
        from(ctx).submit(&request);
        return request.call.create_scene.result;
    }

    fn proxyDuplicateScene(ctx: *anyopaque, copy: api.DuplicateSceneRequest) api.Error!void {
        var request = Request{ .call = .{ .duplicate_scene = .{ .request = copy } } };
        from(ctx).submit(&request);
        return request.call.duplicate_scene.result;
    }

    fn proxyRenameScene(ctx: *anyopaque, allocator: Allocator, move: api.RenameSceneRequest) api.Error!api.RenameSceneResult {
        var request = Request{ .call = .{ .rename_scene = .{ .allocator = allocator, .request = move } } };
        from(ctx).submit(&request);
        return request.call.rename_scene.result;
    }

    fn proxyDeleteScene(ctx: *anyopaque, remove: api.DeleteSceneRequest) api.Error!void {
        var request = Request{ .call = .{ .delete_scene = .{ .request = remove } } };
        from(ctx).submit(&request);
        return request.call.delete_scene.result;
    }

    fn proxySetStartScene(ctx: *anyopaque, path: []const u8) api.Error!void {
        var request = Request{ .call = .{ .set_start_scene = .{ .path = path } } };
        from(ctx).submit(&request);
        return request.call.set_start_scene.result;
    }

    fn proxySetActiveScene(ctx: *anyopaque, path: []const u8) api.Error!void {
        var request = Request{ .call = .{ .set_active_scene = .{ .path = path } } };
        from(ctx).submit(&request);
        return request.call.set_active_scene.result;
    }

    fn proxyScreenshot(ctx: *anyopaque, shot: api.ScreenshotRequest) api.Error!void {
        var request = Request{ .call = .{ .screenshot = .{ .request = shot } } };
        from(ctx).submit(&request);
        return request.call.screenshot.result;
    }

    fn proxyCapture(ctx: *anyopaque, allocator: Allocator, shot: api.CaptureRequest) api.Error!api.CaptureResult {
        var request = Request{ .call = .{ .capture = .{ .allocator = allocator, .request = shot } } };
        from(ctx).submit(&request);
        return request.call.capture.result;
    }

    fn proxyPlaySound(ctx: *anyopaque, play: api.PlaySoundRequest) api.Error!void {
        var request = Request{ .call = .{ .play_sound = .{ .request = play } } };
        from(ctx).submit(&request);
        return request.call.play_sound.result;
    }

    fn proxyPlayCue(ctx: *anyopaque, allocator: Allocator, play: api.PlayCueRequest) api.Error![]u8 {
        var request = Request{ .call = .{ .play_cue = .{ .allocator = allocator, .request = play } } };
        from(ctx).submit(&request);
        return request.call.play_cue.result;
    }

    fn proxySetVariable(ctx: *anyopaque, write: api.SetVariableRequest) api.Error!void {
        var request = Request{ .call = .{ .set_variable = .{ .request = write } } };
        from(ctx).submit(&request);
        return request.call.set_variable.result;
    }

    fn proxySpawnNow(ctx: *anyopaque, entity: api.Entity) api.Error!api.Entity {
        var request = Request{ .call = .{ .spawn_now = .{ .entity = entity } } };
        from(ctx).submit(&request);
        return request.call.spawn_now.result;
    }

    fn proxyUnpackSpawner(ctx: *anyopaque, entity: api.Entity) api.Error!api.UnpackedSpawner {
        var request = Request{ .call = .{ .unpack_spawner = .{ .entity = entity } } };
        from(ctx).submit(&request);
        return request.call.unpack_spawner.result;
    }

    fn proxySetBusVolume(ctx: *anyopaque, write: api.SetBusVolumeRequest) api.Error!void {
        var request = Request{ .call = .{ .set_bus_volume = .{ .request = write } } };
        from(ctx).submit(&request);
        return request.call.set_bus_volume.result;
    }

    fn proxyGetBuses(ctx: *anyopaque, allocator: Allocator) api.Error![]api.BusVolume {
        var request = Request{ .call = .{ .get_buses = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_buses.result;
    }

    fn proxyShowScreen(ctx: *anyopaque, show: api.ShowScreenRequest) api.Error!void {
        var request = Request{ .call = .{ .show_screen = .{ .request = show } } };
        from(ctx).submit(&request);
        return request.call.show_screen.result;
    }

    fn proxyHideScreen(ctx: *anyopaque, hide: api.HideScreenRequest) api.Error!void {
        var request = Request{ .call = .{ .hide_screen = .{ .request = hide } } };
        from(ctx).submit(&request);
        return request.call.hide_screen.result;
    }

    fn proxyGetScreens(ctx: *anyopaque, allocator: Allocator) api.Error![]api.ScreenInfo {
        var request = Request{ .call = .{ .get_screens = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_screens.result;
    }

    fn proxyScreenLayout(ctx: *anyopaque, allocator: Allocator, layout: api.ScreenLayoutRequest) api.Error!api.ScreenLayout {
        var request = Request{ .call = .{ .screen_layout = .{ .allocator = allocator, .request = layout } } };
        from(ctx).submit(&request);
        return request.call.screen_layout.result;
    }

    fn proxyScreenCheck(ctx: *anyopaque, allocator: Allocator, check: api.ScreenCheckRequest) api.Error!api.ScreenCheck {
        var request = Request{ .call = .{ .screen_check = .{ .allocator = allocator, .request = check } } };
        from(ctx).submit(&request);
        return request.call.screen_check.result;
    }

    fn proxyGetTheme(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .get_theme = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_theme.result;
    }

    fn proxyListFonts(ctx: *anyopaque, allocator: Allocator) api.Error![]api.FontEntry {
        var request = Request{ .call = .{ .list_fonts = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_fonts.result;
    }

    fn proxyGetWindowSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .get_window_settings = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_window_settings.result;
    }

    fn proxyGetPhysicsSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .get_physics_settings = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_physics_settings.result;
    }

    fn proxyGetAudioSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .get_audio_settings = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_audio_settings.result;
    }

    fn proxyGetRenderingSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .get_rendering_settings = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_rendering_settings.result;
    }

    fn proxySetRenderingSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
        var request = Request{ .call = .{ .set_rendering_settings = .{ .json = json } } };
        from(ctx).submit(&request);
        return request.call.set_rendering_settings.result;
    }

    fn proxyGetSnapSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .get_snap_settings = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_snap_settings.result;
    }

    fn proxySetSnapSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
        var request = Request{ .call = .{ .set_snap_settings = .{ .json = json } } };
        from(ctx).submit(&request);
        return request.call.set_snap_settings.result;
    }

    fn proxyGetEnvironment(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .get_environment = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_environment.result;
    }

    fn proxySetEnvironment(ctx: *anyopaque, json: []const u8) api.Error!void {
        var request = Request{ .call = .{ .set_environment = .{ .json = json } } };
        from(ctx).submit(&request);
        return request.call.set_environment.result;
    }

    fn proxyGetArtStyle(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .get_art_style = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_art_style.result;
    }

    fn proxyEditTrail(ctx: *anyopaque, allocator: Allocator, request_value: api.EditTrailRequest) api.Error![]u8 {
        var request = Request{ .call = .{ .edit_trail = .{ .allocator = allocator, .request = request_value } } };
        from(ctx).submit(&request);
        return request.call.edit_trail.result;
    }

    fn proxySetArtStyle(ctx: *anyopaque, allocator: Allocator, request_value: api.SetArtStyleRequest) api.Error![]u8 {
        var request = Request{ .call = .{ .set_art_style = .{ .allocator = allocator, .request = request_value } } };
        from(ctx).submit(&request);
        return request.call.set_art_style.result;
    }

    fn proxyListCameraBookmarks(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .list_camera_bookmarks = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_camera_bookmarks.result;
    }

    fn proxySetCameraBookmark(ctx: *anyopaque, json: []const u8) api.Error!void {
        var request = Request{ .call = .{ .set_camera_bookmark = .{ .json = json } } };
        from(ctx).submit(&request);
        return request.call.set_camera_bookmark.result;
    }

    fn proxyDeleteCameraBookmark(ctx: *anyopaque, key: []const u8) api.Error!void {
        var request = Request{ .call = .{ .delete_camera_bookmark = .{ .key = key } } };
        from(ctx).submit(&request);
        return request.call.delete_camera_bookmark.result;
    }

    fn proxyListTagColors(ctx: *anyopaque, allocator: Allocator) api.Error![]api.TagColor {
        var request = Request{ .call = .{ .list_tag_colors = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_tag_colors.result;
    }

    fn proxySetTagColor(ctx: *anyopaque, tag_request: api.TagColorRequest) api.Error!void {
        var request = Request{ .call = .{ .set_tag_color = .{ .request = tag_request } } };
        from(ctx).submit(&request);
        return request.call.set_tag_color.result;
    }

    fn proxyGetMetadataSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .get_metadata_settings = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_metadata_settings.result;
    }

    fn proxySetMetadataSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
        var request = Request{ .call = .{ .set_metadata_settings = .{ .json = json } } };
        from(ctx).submit(&request);
        return request.call.set_metadata_settings.result;
    }

    fn proxySetWindowSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
        var request = Request{ .call = .{ .set_window_settings = .{ .json = json } } };
        from(ctx).submit(&request);
        return request.call.set_window_settings.result;
    }

    fn proxySetPhysicsSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
        var request = Request{ .call = .{ .set_physics_settings = .{ .json = json } } };
        from(ctx).submit(&request);
        return request.call.set_physics_settings.result;
    }

    fn proxySetAudioSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
        var request = Request{ .call = .{ .set_audio_settings = .{ .json = json } } };
        from(ctx).submit(&request);
        return request.call.set_audio_settings.result;
    }

    fn proxySetTheme(ctx: *anyopaque, theme: api.SetThemeRequest) api.Error!void {
        var request = Request{ .call = .{ .set_theme = .{ .request = theme } } };
        from(ctx).submit(&request);
        return request.call.set_theme.result;
    }

    fn proxyGetStrings(ctx: *anyopaque, allocator: Allocator, language: []const u8) api.Error![]api.StringEntry {
        var request = Request{ .call = .{ .get_strings = .{ .allocator = allocator, .language = language } } };
        from(ctx).submit(&request);
        return request.call.get_strings.result;
    }

    fn proxySetString(ctx: *anyopaque, entry: api.SetStringRequest) api.Error!void {
        var request = Request{ .call = .{ .set_string = .{ .request = entry } } };
        from(ctx).submit(&request);
        return request.call.set_string.result;
    }

    fn proxyGetInputMap(ctx: *anyopaque, allocator: Allocator) api.Error![]api.InputAction {
        var request = Request{ .call = .{ .get_input_map = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_input_map.result;
    }

    fn proxyGetInputContexts(ctx: *anyopaque, allocator: Allocator) api.Error![]api.InputContextInfo {
        var request = Request{ .call = .{ .get_input_contexts = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_input_contexts.result;
    }

    fn proxySetInputMap(ctx: *anyopaque, bind: api.SetInputMapRequest) api.Error!void {
        var request = Request{ .call = .{ .set_input_map = .{ .request = bind } } };
        from(ctx).submit(&request);
        return request.call.set_input_map.result;
    }

    fn proxySaveGame(ctx: *anyopaque, write: api.SaveGameRequest) api.Error!void {
        var request = Request{ .call = .{ .save_game = .{ .request = write } } };
        from(ctx).submit(&request);
        return request.call.save_game.result;
    }

    fn proxyLoadGame(ctx: *anyopaque, slot: []const u8) api.Error!void {
        var request = Request{ .call = .{ .load_game = .{ .slot = slot } } };
        from(ctx).submit(&request);
        return request.call.load_game.result;
    }

    fn proxyListSaves(ctx: *anyopaque, allocator: Allocator) api.Error![]api.SaveSummary {
        var request = Request{ .call = .{ .list_saves = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_saves.result;
    }

    fn proxyDeleteSave(ctx: *anyopaque, slot: []const u8) api.Error!void {
        var request = Request{ .call = .{ .delete_save = .{ .slot = slot } } };
        from(ctx).submit(&request);
        return request.call.delete_save.result;
    }

    fn proxyGetProgress(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .get_progress = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_progress.result;
    }

    fn proxyResetProgress(ctx: *anyopaque) api.Error!void {
        var request = Request{ .call = .{ .reset_progress = .{} } };
        from(ctx).submit(&request);
        return request.call.reset_progress.result;
    }

    fn proxyStartLevel(ctx: *anyopaque, level: []const u8) api.Error!void {
        var request = Request{ .call = .{ .start_level = .{ .level = level } } };
        from(ctx).submit(&request);
        return request.call.start_level.result;
    }

    fn proxyGetVariables(ctx: *anyopaque, allocator: Allocator) api.Error![]api.VariableValue {
        var request = Request{ .call = .{ .get_variables = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_variables.result;
    }

    fn proxyImportAsset(ctx: *anyopaque, allocator: Allocator, bring: api.ImportAssetRequest) api.Error!api.ImportResult {
        var request = Request{ .call = .{ .import_asset = .{ .allocator = allocator, .request = bring } } };
        from(ctx).submit(&request);
        return request.call.import_asset.result;
    }

    fn proxyListAssets(ctx: *anyopaque, allocator: Allocator) api.Error![]api.AssetSummary {
        var request = Request{ .call = .{ .list_assets = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_assets.result;
    }

    fn proxyRemoveAsset(ctx: *anyopaque, remove: api.RemoveAssetRequest) api.Error!void {
        var request = Request{ .call = .{ .remove_asset = .{ .request = remove } } };
        from(ctx).submit(&request);
        return request.call.remove_asset.result;
    }

    fn proxyRemoveFile(ctx: *anyopaque, allocator: Allocator, remove: api.RemoveFileRequest) api.Error!api.RemovedFile {
        var request = Request{ .call = .{ .remove_file = .{ .allocator = allocator, .request = remove } } };
        from(ctx).submit(&request);
        return request.call.remove_file.result;
    }

    fn proxyImportAssets(ctx: *anyopaque, allocator: Allocator, bring: api.ImportAssetsRequest) api.Error!api.ImportAssetsResult {
        var request = Request{ .call = .{ .import_assets = .{ .allocator = allocator, .request = bring } } };
        from(ctx).submit(&request);
        return request.call.import_assets.result;
    }

    fn proxyFetchAsset(ctx: *anyopaque, allocator: Allocator, fetch: api.FetchAssetRequest) api.Error!api.ImportAssetsResult {
        var request = Request{ .call = .{ .fetch_asset = .{ .allocator = allocator, .request = fetch } } };
        from(ctx).submit(&request);
        return request.call.fetch_asset.result;
    }

    fn proxyMakeSound(ctx: *anyopaque, allocator: Allocator, make: api.MakeSoundRequest) api.Error!api.MadeAudio {
        var request = Request{ .call = .{ .make_sound = .{ .allocator = allocator, .request = make } } };
        from(ctx).submit(&request);
        return request.call.make_sound.result;
    }

    fn proxyMakeMusic(ctx: *anyopaque, allocator: Allocator, make: api.MakeMusicRequest) api.Error!api.MadeAudio {
        var request = Request{ .call = .{ .make_music = .{ .allocator = allocator, .request = make } } };
        from(ctx).submit(&request);
        return request.call.make_music.result;
    }

    fn proxyAim(ctx: *anyopaque, aim: api.AimRequest) api.Error!api.Aimed {
        var request = Request{ .call = .{ .aim = .{ .request = aim } } };
        from(ctx).submit(&request);
        return request.call.aim.result;
    }

    fn proxyPlace(ctx: *anyopaque, allocator: Allocator, place: api.PlaceRequest) api.Error!api.Placed {
        var request = Request{ .call = .{ .place = .{ .allocator = allocator, .request = place } } };
        from(ctx).submit(&request);
        return request.call.place.result;
    }

    fn proxyCopies(ctx: *anyopaque, allocator: Allocator, wanted: api.CopiesRequest) api.Error!api.Copies {
        var request = Request{ .call = .{ .copies = .{ .allocator = allocator, .request = wanted } } };
        from(ctx).submit(&request);
        return request.call.copies.result;
    }

    fn proxyPlayLook(ctx: *anyopaque, allocator: Allocator, look: api.PlayLookRequest) api.Error!api.PlayLookResult {
        var request = Request{ .call = .{ .play_look = .{ .allocator = allocator, .request = look } } };
        from(ctx).submit(&request);
        return request.call.play_look.result;
    }

    fn proxyGetEntities(ctx: *anyopaque, allocator: Allocator, get: api.GetEntitiesRequest) api.Error!api.EntitiesRead {
        var request = Request{ .call = .{ .get_entities = .{ .allocator = allocator, .request = get } } };
        from(ctx).submit(&request);
        return request.call.get_entities.result;
    }

    fn proxyEditEntities(ctx: *anyopaque, allocator: Allocator, edit: api.EditEntitiesRequest) api.Error!api.EditedEntities {
        var request = Request{ .call = .{ .edit_entities = .{ .allocator = allocator, .request = edit } } };
        from(ctx).submit(&request);
        return request.call.edit_entities.result;
    }

    fn proxyMakeTexture(ctx: *anyopaque, allocator: Allocator, make: api.MakeTextureRequest) api.Error!api.MadeTexture {
        var request = Request{ .call = .{ .make_texture = .{ .allocator = allocator, .request = make } } };
        from(ctx).submit(&request);
        return request.call.make_texture.result;
    }

    fn proxyGetTimeline(ctx: *anyopaque, allocator: Allocator, get: api.GetTimelineRequest) api.Error!api.TimelineAnswer {
        var request = Request{ .call = .{ .get_timeline = .{ .allocator = allocator, .request = get } } };
        from(ctx).submit(&request);
        return request.call.get_timeline.result;
    }

    fn proxySetTimeline(ctx: *anyopaque, allocator: Allocator, set: api.SetTimelineRequest) api.Error!api.TimelineAnswer {
        var request = Request{ .call = .{ .set_timeline = .{ .allocator = allocator, .request = set } } };
        from(ctx).submit(&request);
        return request.call.set_timeline.result;
    }

    fn proxyTimelineStrip(ctx: *anyopaque, allocator: Allocator, strip: api.TimelineStripRequest) api.Error!api.TimelineAnswer {
        var request = Request{ .call = .{ .timeline_strip = .{ .allocator = allocator, .request = strip } } };
        from(ctx).submit(&request);
        return request.call.timeline_strip.result;
    }

    fn proxyPlayTimeline(ctx: *anyopaque, allocator: Allocator, play: api.PlayTimelineRequest) api.Error!api.TimelineAnswer {
        var request = Request{ .call = .{ .play_timeline = .{ .allocator = allocator, .request = play } } };
        from(ctx).submit(&request);
        return request.call.play_timeline.result;
    }

    fn proxyEffects(ctx: *anyopaque, allocator: Allocator, asked: api.EffectsRequest) api.Error!api.EffectsReport {
        var request = Request{ .call = .{ .effects = .{ .allocator = allocator, .request = asked } } };
        from(ctx).submit(&request);
        return request.call.effects.result;
    }

    fn proxyMakeEffect(ctx: *anyopaque, allocator: Allocator, asked: api.MakeEffectRequest) api.Error!api.MadeEffect {
        var request = Request{ .call = .{ .make_effect = .{ .allocator = allocator, .request = asked } } };
        from(ctx).submit(&request);
        return request.call.make_effect.result;
    }

    fn proxyEffectStrip(ctx: *anyopaque, allocator: Allocator, asked: api.EffectStripRequest) api.Error!api.EffectStrip {
        var request = Request{ .call = .{ .effect_strip = .{ .allocator = allocator, .request = asked } } };
        from(ctx).submit(&request);
        return request.call.effect_strip.result;
    }

    fn proxyBakeEffect(ctx: *anyopaque, allocator: Allocator, asked: api.BakeEffectRequest) api.Error!api.BakedEffect {
        var request = Request{ .call = .{ .bake_effect = .{ .allocator = allocator, .request = asked } } };
        from(ctx).submit(&request);
        return request.call.bake_effect.result;
    }

    fn proxyLaneNew(ctx: *anyopaque, allocator: Allocator, lane: api.LaneNewRequest) api.Error!api.LaneAnswer {
        var request = Request{ .call = .{ .lane_new = .{ .allocator = allocator, .request = lane } } };
        from(ctx).submit(&request);
        return request.call.lane_new.result;
    }

    fn proxyLaneLs(ctx: *anyopaque, allocator: Allocator) api.Error!api.LaneList {
        var request = Request{ .call = .{ .lane_ls = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.lane_ls.result;
    }

    fn proxyLaneStop(ctx: *anyopaque, allocator: Allocator, name: []const u8) api.Error!api.LaneAnswer {
        var request = Request{ .call = .{ .lane_stop = .{ .allocator = allocator, .name = name } } };
        from(ctx).submit(&request);
        return request.call.lane_stop.result;
    }

    fn proxyLaneRm(ctx: *anyopaque, allocator: Allocator, lane: api.LaneRmRequest) api.Error!api.LaneAnswer {
        var request = Request{ .call = .{ .lane_rm = .{ .allocator = allocator, .request = lane } } };
        from(ctx).submit(&request);
        return request.call.lane_rm.result;
    }

    fn proxyLaneKeep(ctx: *anyopaque, allocator: Allocator, keep: api.LaneKeepRequest) api.Error!api.LaneKeepAnswer {
        var request = Request{ .call = .{ .lane_keep = .{ .allocator = allocator, .request = keep } } };
        from(ctx).submit(&request);
        return request.call.lane_keep.result;
    }

    fn proxyMergeLane(ctx: *anyopaque, allocator: Allocator, merge: api.MergeLaneRequest) api.Error!api.MergeLaneAnswer {
        var request = Request{ .call = .{ .merge_lane = .{ .allocator = allocator, .request = merge } } };
        from(ctx).submit(&request);
        return request.call.merge_lane.result;
    }

    fn proxyCreditAsset(ctx: *anyopaque, credit: api.CreditAssetRequest) api.Error!void {
        var request = Request{ .call = .{ .credit_asset = .{ .request = credit } } };
        from(ctx).submit(&request);
        return request.call.credit_asset.result;
    }

    fn proxyTripoCheck(ctx: *anyopaque, allocator: Allocator, pictures: api.TripoPicturesRequest) api.Error!api.TripoPlanResult {
        var request = Request{ .call = .{ .tripo_check = .{ .allocator = allocator, .request = pictures } } };
        from(ctx).submit(&request);
        return request.call.tripo_check.result;
    }

    fn proxyTripoGenerate(ctx: *anyopaque, allocator: Allocator, generate: api.TripoGenerateRequest) api.Error!api.TripoPlanResult {
        var request = Request{ .call = .{ .tripo_generate = .{ .allocator = allocator, .request = generate } } };
        from(ctx).submit(&request);
        return request.call.tripo_generate.result;
    }

    fn proxyTripoPoll(ctx: *anyopaque, allocator: Allocator, job: api.TripoJobRequest) api.Error!api.TripoJobResult {
        var request = Request{ .call = .{ .tripo_poll = .{ .allocator = allocator, .request = job } } };
        from(ctx).submit(&request);
        return request.call.tripo_poll.result;
    }

    fn proxyTripoDownload(ctx: *anyopaque, allocator: Allocator, job: api.TripoJobRequest) api.Error!api.TripoJobResult {
        var request = Request{ .call = .{ .tripo_download = .{ .allocator = allocator, .request = job } } };
        from(ctx).submit(&request);
        return request.call.tripo_download.result;
    }

    fn proxyTripoImport(ctx: *anyopaque, allocator: Allocator, import: api.TripoImportRequest) api.Error!api.TripoJobResult {
        var request = Request{ .call = .{ .tripo_import = .{ .allocator = allocator, .request = import } } };
        from(ctx).submit(&request);
        return request.call.tripo_import.result;
    }

    fn proxyTripoClean(ctx: *anyopaque, allocator: Allocator, clean: api.TripoCleanRequest) api.Error!api.TripoJobResult {
        var request = Request{ .call = .{ .tripo_clean = .{ .allocator = allocator, .request = clean } } };
        from(ctx).submit(&request);
        return request.call.tripo_clean.result;
    }

    fn proxyTripoJobs(ctx: *anyopaque, allocator: Allocator) api.Error!api.TripoJobsResult {
        var request = Request{ .call = .{ .tripo_jobs = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.tripo_jobs.result;
    }

    fn proxySetPlayState(ctx: *anyopaque, state: api.PlayState) api.Error!void {
        var request = Request{ .call = .{ .set_play_state = .{ .state = state } } };
        from(ctx).submit(&request);
        return request.call.set_play_state.result;
    }

    fn proxyGetPlayState(ctx: *anyopaque) api.PlayState {
        var request = Request{ .call = .{ .get_play_state = .{} } };
        from(ctx).submit(&request);
        return request.call.get_play_state.result;
    }

    fn proxyStep(ctx: *anyopaque, frames: u32) api.Error!void {
        var request = Request{ .call = .{ .step = .{ .frames = frames } } };
        from(ctx).submit(&request);
        return request.call.step.result;
    }

    fn proxySetTimeControls(ctx: *anyopaque, controls: api.TimeControlsRequest) api.Error!void {
        var request = Request{ .call = .{ .set_time_controls = .{ .request = controls } } };
        from(ctx).submit(&request);
        return request.call.set_time_controls.result;
    }

    fn proxyPlayFromHere(ctx: *anyopaque, view: api.PlayFromHereRequest) api.Error!void {
        var request = Request{ .call = .{ .play_from_here = .{ .request = view } } };
        from(ctx).submit(&request);
        return request.call.play_from_here.result;
    }

    fn proxyRestartFromCheckpoint(ctx: *anyopaque) api.Error!void {
        var request = Request{ .call = .{ .restart_from_checkpoint = .{} } };
        from(ctx).submit(&request);
        return request.call.restart_from_checkpoint.result;
    }

    fn proxyLogs(ctx: *anyopaque, allocator: Allocator, max: u32) api.Error![]api.LogLine {
        var request = Request{ .call = .{ .logs = .{ .allocator = allocator, .max = max } } };
        from(ctx).submit(&request);
        return request.call.logs.result;
    }

    fn proxyCheck(ctx: *anyopaque, allocator: Allocator) api.Error!api.CheckResult {
        var request = Request{ .call = .{ .check = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.check.result;
    }

    fn proxyCheckpoint(ctx: *anyopaque, allocator: Allocator, checkpoint_request: api.CheckpointRequest) api.Error!api.CheckpointResult {
        var request = Request{ .call = .{ .checkpoint = .{ .allocator = allocator, .request = checkpoint_request } } };
        from(ctx).submit(&request);
        return request.call.checkpoint.result;
    }

    fn proxyListPlayChanges(ctx: *anyopaque, allocator: Allocator) api.Error!api.PlayChangeList {
        var request = Request{ .call = .{ .list_play_changes = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_play_changes.result;
    }

    fn proxyWritePublishWorkflow(ctx: *anyopaque, allocator: Allocator, request: api.PublishWorkflowRequest) api.Error!api.PublishWorkflowResult {
        var message = Request{ .call = .{ .write_publish_workflow = .{ .allocator = allocator, .request = request } } };
        from(ctx).submit(&message);
        return message.call.write_publish_workflow.result;
    }

    fn proxyBuildNative(ctx: *anyopaque, allocator: Allocator, request: api.NativeBuildRequest) api.Error!api.NativeBuildResult {
        var message = Request{ .call = .{ .build_native = .{ .allocator = allocator, .request = request } } };
        from(ctx).submit(&message);
        return message.call.build_native.result;
    }

    fn proxyBlenderStatus(ctx: *anyopaque, allocator: Allocator, request: api.BlenderStatusRequest) api.Error!api.BlenderStatus {
        var message = Request{ .call = .{ .blender_status = .{ .allocator = allocator, .request = request } } };
        from(ctx).submit(&message);
        return message.call.blender_status.result;
    }

    fn proxySetupBlender(ctx: *anyopaque, allocator: Allocator, request: api.BlenderSetupRequest) api.Error!api.BlenderSetupResult {
        var message = Request{ .call = .{ .setup_blender = .{ .allocator = allocator, .request = request } } };
        from(ctx).submit(&message);
        return message.call.setup_blender.result;
    }

    fn proxyBlenderRun(ctx: *anyopaque, allocator: Allocator, request: api.BlenderRunRequest) api.Error!api.BlenderRunResult {
        var message = Request{ .call = .{ .blender_run = .{ .allocator = allocator, .request = request } } };
        from(ctx).submit(&message);
        return message.call.blender_run.result;
    }

    fn proxyBlenderRender(ctx: *anyopaque, allocator: Allocator, request: api.BlenderRenderRequest) api.Error!api.BlenderRenderResult {
        var message = Request{ .call = .{ .blender_render = .{ .allocator = allocator, .request = request } } };
        from(ctx).submit(&message);
        return message.call.blender_render.result;
    }

    fn proxyBlenderExport(ctx: *anyopaque, allocator: Allocator, request: api.BlenderExportRequest) api.Error!api.BlenderExportResult {
        var message = Request{ .call = .{ .blender_export = .{ .allocator = allocator, .request = request } } };
        from(ctx).submit(&message);
        return message.call.blender_export.result;
    }

    /// `blender_stages` needs no Session (the embedded scripts only), so it
    /// is answered here, on the caller's thread, without a frame's wait.
    fn proxyBlenderStages(_: *anyopaque, allocator: Allocator, request: api.BlenderStagesRequest) api.Error!api.BlenderStagesResult {
        return @import("blender_ops.zig").blenderStages(allocator, request);
    }

    fn proxyArtCheck(ctx: *anyopaque, allocator: Allocator, kind: api.ArtCheckKind, request: api.ArtCheckRequest) api.Error!api.ArtCheckResult {
        var message = Request{ .call = .{ .art_check = .{ .allocator = allocator, .kind = kind, .request = request } } };
        from(ctx).submit(&message);
        return message.call.art_check.result;
    }

    fn proxyWriteAgentFiles(ctx: *anyopaque) api.Error!api.AgentFilesResult {
        var request = Request{ .call = .{ .write_agent_files = .{} } };
        from(ctx).submit(&request);
        return request.call.write_agent_files.result;
    }

    fn proxyKeepPlayChanges(ctx: *anyopaque, allocator: Allocator) api.Error!api.KeptPlayChanges {
        var request = Request{ .call = .{ .keep_play_changes = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.keep_play_changes.result;
    }

    fn proxyDiscardPlayChanges(ctx: *anyopaque) api.Error!u32 {
        var request = Request{ .call = .{ .discard_play_changes = .{} } };
        from(ctx).submit(&request);
        return request.call.discard_play_changes.result;
    }

    fn proxySchema(ctx: *anyopaque, allocator: Allocator, component: ?[]const u8) api.Error![]const u8 {
        var request = Request{ .call = .{ .schema = .{ .allocator = allocator, .component = component } } };
        from(ctx).submit(&request);
        return request.call.schema.result;
    }

    fn proxyHowTo(ctx: *anyopaque, allocator: Allocator, asked: api.HowToRequest) api.Error![]const u8 {
        var request = Request{ .call = .{ .how_to = .{ .allocator = allocator, .request = asked } } };
        from(ctx).submit(&request);
        return request.call.how_to.result;
    }

    fn proxyRumble(ctx: *anyopaque, rumble: api.RumbleRequest) api.Error!api.RumbleResult {
        var request = Request{ .call = .{ .rumble = .{ .request = rumble } } };
        from(ctx).submit(&request);
        return request.call.rumble.result;
    }

    fn proxyControllers(ctx: *anyopaque, allocator: Allocator, asked: api.ControllersRequest) api.Error!api.ControllersResult {
        var request = Request{ .call = .{ .controllers = .{ .allocator = allocator, .request = asked } } };
        from(ctx).submit(&request);
        return request.call.controllers.result;
    }

    fn proxyPlayerSettings(ctx: *anyopaque, allocator: Allocator, asked: api.PlayerSettingsRequest) api.Error!api.PlayerSettings {
        var request = Request{ .call = .{ .player_settings = .{ .allocator = allocator, .request = asked } } };
        from(ctx).submit(&request);
        return request.call.player_settings.result;
    }

    fn proxySubtitles(ctx: *anyopaque, allocator: Allocator, asked: api.SubtitlesRequest) api.Error!api.Subtitles {
        var request = Request{ .call = .{ .subtitles = .{ .allocator = allocator, .request = asked } } };
        from(ctx).submit(&request);
        return request.call.subtitles.result;
    }

    fn proxyCheckColorblind(ctx: *anyopaque, allocator: Allocator, asked: api.ColorblindRequest) api.Error!api.ColorblindReport {
        var request = Request{ .call = .{ .check_colorblind = .{ .allocator = allocator, .request = asked } } };
        from(ctx).submit(&request);
        return request.call.check_colorblind.result;
    }

    fn proxyInjectInput(ctx: *anyopaque, inject: api.InjectInputRequest) api.Error!void {
        var request = Request{ .call = .{ .inject_input = .{ .request = inject } } };
        from(ctx).submit(&request);
        return request.call.inject_input.result;
    }

    fn proxyGetState(ctx: *anyopaque, allocator: Allocator, state: api.StateRequest) api.Error!api.StateResult {
        var request = Request{ .call = .{ .get_state = .{ .allocator = allocator, .request = state } } };
        from(ctx).submit(&request);
        return request.call.get_state.result;
    }

    fn proxyEvents(ctx: *anyopaque, allocator: Allocator, filter: api.EventFilter) api.Error![]api.EventRecord {
        var request = Request{ .call = .{ .events = .{ .allocator = allocator, .filter = filter } } };
        from(ctx).submit(&request);
        return request.call.events.result;
    }

    fn proxyProbePixels(ctx: *anyopaque, probe: api.ProbeRequest) api.Error!api.ProbeResult {
        var request = Request{ .call = .{ .probe_pixels = .{ .request = probe } } };
        from(ctx).submit(&request);
        return request.call.probe_pixels.result;
    }

    fn proxyRunTests(ctx: *anyopaque, allocator: Allocator, tests: api.TestRunRequest) api.Error!api.TestRunResult {
        var request = Request{ .call = .{ .run_tests = .{ .allocator = allocator, .request = tests } } };
        from(ctx).submit(&request);
        return request.call.run_tests.result;
    }

    fn proxyBench(ctx: *anyopaque, allocator: Allocator, measure: api.BenchRequest) api.Error!api.BenchResult {
        var request = Request{ .call = .{ .bench = .{ .allocator = allocator, .request = measure } } };
        from(ctx).submit(&request);
        return request.call.bench.result;
    }

    fn proxySnapshot(ctx: *anyopaque, save: api.SnapshotRequest) api.Error!void {
        var request = Request{ .call = .{ .snapshot = .{ .request = save } } };
        from(ctx).submit(&request);
        return request.call.snapshot.result;
    }

    fn proxyLoadSnapshot(ctx: *anyopaque, name: []const u8) api.Error!void {
        var request = Request{ .call = .{ .load_snapshot = .{ .name = name } } };
        from(ctx).submit(&request);
        return request.call.load_snapshot.result;
    }

    fn proxyReplay(ctx: *anyopaque, allocator: Allocator, run: api.ReplayRequest) api.Error!api.ReplayResult {
        var request = Request{ .call = .{ .replay = .{ .allocator = allocator, .request = run } } };
        from(ctx).submit(&request);
        return request.call.replay.result;
    }

    fn proxyListSnapshots(ctx: *anyopaque, allocator: Allocator) api.Error![]api.SnapshotSummary {
        var request = Request{ .call = .{ .list_snapshots = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_snapshots.result;
    }

    fn proxyListReplays(ctx: *anyopaque, allocator: Allocator) api.Error![]api.ReplaySummary {
        var request = Request{ .call = .{ .list_replays = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_replays.result;
    }

    fn proxyNetSimulate(ctx: *anyopaque, allocator: Allocator, request_value: api.NetSimulateRequest) api.Error!api.NetSimulateResult {
        var request = Request{ .call = .{ .net_simulate = .{ .allocator = allocator, .request = request_value } } };
        from(ctx).submit(&request);
        return request.call.net_simulate.result;
    }

    fn proxyNetStatus(ctx: *anyopaque, allocator: Allocator) api.Error!api.NetStatus {
        var request = Request{ .call = .{ .net_status = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.net_status.result;
    }

    fn proxyJudgedShots(ctx: *anyopaque, allocator: Allocator, question: api.JudgedShotsRequest) api.Error![]u8 {
        var request = Request{ .call = .{ .judged_shots = .{ .allocator = allocator, .request = question } } };
        from(ctx).submit(&request);
        return request.call.judged_shots.result;
    }

    fn proxyWhoIsTold(ctx: *anyopaque, allocator: Allocator, question: api.WhoIsToldRequest) api.Error![]u8 {
        var request = Request{ .call = .{ .who_is_told = .{ .allocator = allocator, .request = question } } };
        from(ctx).submit(&request);
        return request.call.who_is_told.result;
    }

    fn proxyAllowGameNetwork(ctx: *anyopaque, allocator: Allocator, request_text: []const u8) api.Error!api.GameNetworkAnswer {
        var request = Request{ .call = .{ .allow_game_network = .{ .allocator = allocator, .request = request_text } } };
        from(ctx).submit(&request);
        return request.call.allow_game_network.result;
    }

    fn proxySetAgentModel(ctx: *anyopaque, allocator: Allocator, request_value: api.AgentModelRequest) api.Error!api.AgentModelChoice {
        var request = Request{ .call = .{ .set_agent_model = .{ .allocator = allocator, .request = request_value } } };
        from(ctx).submit(&request);
        return request.call.set_agent_model.result;
    }

    fn proxyGetTimings(ctx: *anyopaque, allocator: Allocator) api.Error!api.BenchResult {
        var request = Request{ .call = .{ .get_timings = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_timings.result;
    }

    fn proxyFighterFrames(ctx: *anyopaque, allocator: Allocator, request_value: api.FighterFramesRequest) api.Error!api.FighterFramesResult {
        var request = Request{ .call = .{ .fighter_frames = .{ .allocator = allocator, .request = request_value } } };
        from(ctx).submit(&request);
        return request.call.fighter_frames.result;
    }

    fn proxyBakeVat(ctx: *anyopaque, allocator: Allocator, request_value: api.BakeVatRequest) api.Error!api.BakeVatResult {
        var request = Request{ .call = .{ .bake_vat = .{ .allocator = allocator, .request = request_value } } };
        from(ctx).submit(&request);
        return request.call.bake_vat.result;
    }

    fn proxyRenderAsset(ctx: *anyopaque, allocator: Allocator, request_value: api.RenderAssetRequest) api.Error!api.RenderAssetResult {
        var request = Request{ .call = .{ .render_asset = .{ .allocator = allocator, .request = request_value } } };
        from(ctx).submit(&request);
        return request.call.render_asset.result;
    }

    fn proxyPerfReport(ctx: *anyopaque, allocator: Allocator, request_value: api.PerfReportRequest) api.Error!api.PerfReport {
        var request = Request{ .call = .{ .perf_report = .{ .allocator = allocator, .request = request_value } } };
        from(ctx).submit(&request);
        return request.call.perf_report.result;
    }

    fn proxyMemoryReport(ctx: *anyopaque, allocator: Allocator, request_value: api.MemoryReportRequest) api.Error!api.MemoryReport {
        var request = Request{ .call = .{ .memory_report = .{ .allocator = allocator, .request = request_value } } };
        from(ctx).submit(&request);
        return request.call.memory_report.result;
    }

    fn proxyGetPerf(ctx: *anyopaque, allocator: Allocator) api.Error!api.PerfResult {
        var request = Request{ .call = .{ .get_perf = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_perf.result;
    }

    fn proxyGetPerfSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .get_perf_settings = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_perf_settings.result;
    }

    fn proxyGetNetSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .get_net_settings = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_net_settings.result;
    }

    fn proxySetNetSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
        var request = Request{ .call = .{ .set_net_settings = .{ .json = json } } };
        from(ctx).submit(&request);
        return request.call.set_net_settings.result;
    }

    fn proxySetPerfSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
        var request = Request{ .call = .{ .set_perf_settings = .{ .json = json } } };
        from(ctx).submit(&request);
        return request.call.set_perf_settings.result;
    }

    fn proxyGetSigning(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .get_signing = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_signing.result;
    }

    fn proxySetSigning(ctx: *anyopaque, json: []const u8) api.Error!void {
        var request = Request{ .call = .{ .set_signing = .{ .json = json } } };
        from(ctx).submit(&request);
        return request.call.set_signing.result;
    }

    fn proxyTestSigning(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .test_signing = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.test_signing.result;
    }

    fn proxyCheckEngineUpdate(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .check_engine_update = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.check_engine_update.result;
    }

    fn proxyApplyEngineUpdate(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .apply_engine_update = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.apply_engine_update.result;
    }

    fn proxyRollbackEngineUpdate(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .rollback_engine_update = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.rollback_engine_update.result;
    }

    fn proxySetUpdateChannel(ctx: *anyopaque, allocator: Allocator, channel: []const u8) api.Error![]u8 {
        var request = Request{ .call = .{ .set_update_channel = .{ .allocator = allocator, .channel = channel } } };
        from(ctx).submit(&request);
        return request.call.set_update_channel.result;
    }

    fn proxyListEngines(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .list_engines = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_engines.result;
    }

    fn proxyFetchEngine(ctx: *anyopaque, allocator: Allocator, version: []const u8) api.Error![]u8 {
        var request = Request{ .call = .{ .fetch_engine = .{ .allocator = allocator, .version = version } } };
        from(ctx).submit(&request);
        return request.call.fetch_engine.result;
    }

    fn proxyKeepEngine(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .keep_engine = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.keep_engine.result;
    }

    fn proxyUpgradeProject(ctx: *anyopaque, allocator: Allocator, upgrade: api.UpgradeRequest) api.Error![]u8 {
        var request = Request{ .call = .{ .upgrade_project = .{ .allocator = allocator, .request = upgrade } } };
        from(ctx).submit(&request);
        return request.call.upgrade_project.result;
    }

    fn proxyBehaviour(ctx: *anyopaque, allocator: Allocator, asked: api.BehaviourRequest) api.Error![]u8 {
        var request = Request{ .call = .{ .behaviour = .{ .allocator = allocator, .request = asked } } };
        from(ctx).submit(&request);
        return request.call.behaviour.result;
    }

    fn proxySampleSaves(ctx: *anyopaque, allocator: Allocator, asked: api.SampleSavesRequest) api.Error![]u8 {
        var request = Request{ .call = .{ .sample_saves = .{ .allocator = allocator, .request = asked } } };
        from(ctx).submit(&request);
        return request.call.sample_saves.result;
    }

    fn proxyReparent(ctx: *anyopaque, move: api.ReparentRequest) api.Error!void {
        var request = Request{ .call = .{ .reparent = .{ .request = move } } };
        from(ctx).submit(&request);
        return request.call.reparent.result;
    }

    fn proxyDuplicate(ctx: *anyopaque, allocator: Allocator, entities: []const api.Entity) api.Error![]api.Entity {
        var request = Request{ .call = .{ .duplicate = .{ .allocator = allocator, .entities = entities } } };
        from(ctx).submit(&request);
        return request.call.duplicate.result;
    }

    fn proxyListPrefabs(ctx: *anyopaque, allocator: Allocator) api.Error![]api.PrefabSummary {
        var request = Request{ .call = .{ .list_prefabs = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_prefabs.result;
    }

    fn proxyMakePrefab(ctx: *anyopaque, allocator: Allocator, make: api.MakePrefabRequest) api.Error!api.MadePrefab {
        var request = Request{ .call = .{ .make_prefab = .{ .allocator = allocator, .request = make } } };
        from(ctx).submit(&request);
        return request.call.make_prefab.result;
    }

    fn proxyMakeRagdoll(ctx: *anyopaque, make: api.MakeRagdollRequest) api.Error!api.Entity {
        var request = Request{ .call = .{ .make_ragdoll = .{ .request = make } } };
        from(ctx).submit(&request);
        return request.call.make_ragdoll.result;
    }

    fn proxyBreakNow(ctx: *anyopaque, entity: api.Entity) api.Error!u32 {
        var request = Request{ .call = .{ .break_now = .{ .entity = entity } } };
        from(ctx).submit(&request);
        return request.call.break_now.result;
    }

    fn proxyRagdollPose(ctx: *anyopaque, pose: api.RagdollPoseRequest) api.Error!void {
        var request = Request{ .call = .{ .ragdoll_pose = .{ .request = pose } } };
        from(ctx).submit(&request);
        return request.call.ragdoll_pose.result;
    }

    fn proxyCrowdStats(ctx: *anyopaque, allocator: Allocator) api.Error!api.CrowdStats {
        var request = Request{ .call = .{ .crowd_stats = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.crowd_stats.result;
    }

    fn proxyClothStats(ctx: *anyopaque, allocator: Allocator) api.Error!api.ClothStats {
        var request = Request{ .call = .{ .cloth_stats = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.cloth_stats.result;
    }

    fn proxyAnimationStates(ctx: *anyopaque, allocator: Allocator, states: api.AnimationStatesRequest) api.Error!api.AnimationStatesReport {
        var request = Request{ .call = .{ .animation_states = .{ .allocator = allocator, .request = states } } };
        from(ctx).submit(&request);
        return request.call.animation_states.result;
    }

    fn proxyAnimationGraph(ctx: *anyopaque, allocator: Allocator, graph: api.AnimationGraphRequest) api.Error!api.AnimationGraphResult {
        var request = Request{ .call = .{ .animation_graph = .{ .allocator = allocator, .request = graph } } };
        from(ctx).submit(&request);
        return request.call.animation_graph.result;
    }

    fn proxyMakeBody(ctx: *anyopaque, allocator: Allocator, make: api.MakeBodyRequest) api.Error!api.BodyReport {
        var request = Request{ .call = .{ .make_body = .{ .allocator = allocator, .request = make } } };
        from(ctx).submit(&request);
        return request.call.make_body.result;
    }

    fn proxyGetBody(ctx: *anyopaque, allocator: Allocator, get: api.GetBodyRequest) api.Error!api.BodyReport {
        var request = Request{ .call = .{ .get_body = .{ .allocator = allocator, .request = get } } };
        from(ctx).submit(&request);
        return request.call.get_body.result;
    }

    fn proxyRagdollStats(ctx: *anyopaque, allocator: Allocator) api.Error!api.RagdollStats {
        var request = Request{ .call = .{ .ragdoll_stats = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.ragdoll_stats.result;
    }

    fn proxyPoseBones(ctx: *anyopaque, allocator: Allocator, pose: api.PoseBonesRequest) api.Error!api.PoseBonesReport {
        var request = Request{ .call = .{ .pose_bones = .{ .allocator = allocator, .request = pose } } };
        from(ctx).submit(&request);
        return request.call.pose_bones.result;
    }

    fn proxyBlendShapes(ctx: *anyopaque, allocator: Allocator, shapes: api.BlendShapesRequest) api.Error!api.BlendShapesReport {
        var request = Request{ .call = .{ .blend_shapes = .{ .allocator = allocator, .request = shapes } } };
        from(ctx).submit(&request);
        return request.call.blend_shapes.result;
    }

    fn proxyBorrowClips(ctx: *anyopaque, allocator: Allocator, borrow: api.BorrowClipsRequest) api.Error!api.BorrowClipsReport {
        var request = Request{ .call = .{ .borrow_clips = .{ .allocator = allocator, .request = borrow } } };
        from(ctx).submit(&request);
        return request.call.borrow_clips.result;
    }

    fn proxyLimbStats(ctx: *anyopaque, allocator: Allocator) api.Error!api.LimbStats {
        var request = Request{ .call = .{ .limb_stats = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.limb_stats.result;
    }

    fn proxyCheckCreature(ctx: *anyopaque, allocator: Allocator, asked: api.CreatureRequest) api.Error!api.CreatureResult {
        var request = Request{ .call = .{ .check_creature = .{ .allocator = allocator, .request = asked } } };
        from(ctx).submit(&request);
        return request.call.check_creature.result;
    }

    fn proxyNavReport(ctx: *anyopaque, allocator: Allocator, asked: api.NavReportRequest) api.Error!api.NavReport {
        var request = Request{ .call = .{ .nav_report = .{ .allocator = allocator, .request = asked } } };
        from(ctx).submit(&request);
        return request.call.nav_report.result;
    }

    fn proxyNavRoute(ctx: *anyopaque, allocator: Allocator, asked: api.NavRouteRequest) api.Error!api.NavRoute {
        var request = Request{ .call = .{ .nav_route = .{ .allocator = allocator, .request = asked } } };
        from(ctx).submit(&request);
        return request.call.nav_route.result;
    }

    fn proxyCrowdSpawn(ctx: *anyopaque, spawn: api.CrowdSpawnRequest) api.Error!api.CrowdSpawnResult {
        var request = Request{ .call = .{ .crowd_spawn = .{ .request = spawn } } };
        from(ctx).submit(&request);
        return request.call.crowd_spawn.result;
    }

    fn proxyCrowdDamage(ctx: *anyopaque, damage: api.CrowdDamageRequest) api.Error!api.CrowdDamageResult {
        var request = Request{ .call = .{ .crowd_damage = .{ .request = damage } } };
        from(ctx).submit(&request);
        return request.call.crowd_damage.result;
    }

    fn proxyCrowdQuery(ctx: *anyopaque, allocator: Allocator, query: api.CrowdQueryRequest) api.Error!api.CrowdQueryResult {
        var request = Request{ .call = .{ .crowd_query = .{ .allocator = allocator, .request = query } } };
        from(ctx).submit(&request);
        return request.call.crowd_query.result;
    }

    fn proxyInstantiate(ctx: *anyopaque, place: api.InstantiateRequest) api.Error!api.Entity {
        var request = Request{ .call = .{ .instantiate = .{ .request = place } } };
        from(ctx).submit(&request);
        return request.call.instantiate.result;
    }

    fn proxyApplyPrefab(ctx: *anyopaque, allocator: Allocator, apply: api.ApplyPrefabRequest) api.Error!api.AppliedPrefab {
        var request = Request{ .call = .{ .apply_prefab = .{ .allocator = allocator, .request = apply } } };
        from(ctx).submit(&request);
        return request.call.apply_prefab.result;
    }

    fn proxyRevertOverrides(ctx: *anyopaque, revert: api.RevertOverridesRequest) api.Error!void {
        var request = Request{ .call = .{ .revert_overrides = .{ .request = revert } } };
        from(ctx).submit(&request);
        return request.call.revert_overrides.result;
    }

    fn proxyTransform(ctx: *anyopaque, move: api.TransformRequest) api.Error!void {
        var request = Request{ .call = .{ .transform = .{ .request = move } } };
        from(ctx).submit(&request);
        return request.call.transform.result;
    }

    fn proxySelect(ctx: *anyopaque, selection: api.SelectRequest) api.Error!void {
        var request = Request{ .call = .{ .select = .{ .request = selection } } };
        from(ctx).submit(&request);
        return request.call.select.result;
    }

    fn proxyGetSelection(ctx: *anyopaque, allocator: Allocator) api.Error!api.SelectionResult {
        var request = Request{ .call = .{ .get_selection = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_selection.result;
    }

    fn proxyGetDebugDraw(ctx: *anyopaque) api.Error!api.DebugDraw {
        var request = Request{ .call = .{ .get_debug_draw = .{} } };
        from(ctx).submit(&request);
        return request.call.get_debug_draw.result;
    }

    fn proxySetDebugDraw(ctx: *anyopaque, change: api.DebugDrawRequest) api.Error!api.DebugDraw {
        var request = Request{ .call = .{ .set_debug_draw = .{ .request = change } } };
        from(ctx).submit(&request);
        return request.call.set_debug_draw.result;
    }

    fn proxyDebugView(ctx: *anyopaque, change: ?api.DebugView) api.Error!api.DebugView {
        var request = Request{ .call = .{ .debug_view = .{ .change = change } } };
        from(ctx).submit(&request);
        return request.call.debug_view.result;
    }

    // ─── Checkpoint history (docs/HISTORY.md) ────────────────────────────

    fn proxyHistory(ctx: *anyopaque, allocator: Allocator, options: api.HistoryOptions) api.HistoryError!api.HistoryLog {
        var request = Request{ .call = .{ .history = .{ .allocator = allocator, .options = options } } };
        from(ctx).submit(&request);
        return request.call.history.result;
    }

    fn proxyStartHistory(ctx: *anyopaque, allocator: Allocator) api.HistoryError!api.CheckpointResult {
        var request = Request{ .call = .{ .start_history = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.start_history.result;
    }

    fn proxyPlanRollback(ctx: *anyopaque, allocator: Allocator, id: []const u8) api.HistoryError!api.RollbackPlan {
        var request = Request{ .call = .{ .plan_rollback = .{ .allocator = allocator, .id = id } } };
        from(ctx).submit(&request);
        return request.call.plan_rollback.result;
    }

    fn proxyRollback(ctx: *anyopaque, allocator: Allocator, roll: api.RollbackRequest) api.HistoryError!api.RollbackResult {
        var request = Request{ .call = .{ .rollback = .{ .allocator = allocator, .request = roll } } };
        from(ctx).submit(&request);
        return request.call.rollback.result;
    }

    fn proxyReturnToLatest(ctx: *anyopaque, allocator: Allocator, choices: api.RollbackChoices) api.HistoryError!api.RollbackResult {
        var request = Request{ .call = .{ .return_to_latest = .{ .allocator = allocator, .choices = choices } } };
        from(ctx).submit(&request);
        return request.call.return_to_latest.result;
    }

    fn proxySaveVersion(ctx: *anyopaque, allocator: Allocator, save: api.SaveVersionRequest) api.HistoryError![]u8 {
        var request = Request{ .call = .{ .save_version = .{ .allocator = allocator, .request = save } } };
        from(ctx).submit(&request);
        return request.call.save_version.result;
    }

    fn proxyListVersions(ctx: *anyopaque, allocator: Allocator) api.HistoryError!api.VersionList {
        var request = Request{ .call = .{ .list_versions = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_versions.result;
    }

    fn proxyDeleteVersion(ctx: *anyopaque, allocator: Allocator, name: []const u8) api.HistoryError!void {
        var request = Request{ .call = .{ .delete_version = .{ .allocator = allocator, .name = name } } };
        from(ctx).submit(&request);
        return request.call.delete_version.result;
    }

    fn proxyFork(ctx: *anyopaque, allocator: Allocator, branch: api.ForkRequest) api.HistoryError![]u8 {
        var request = Request{ .call = .{ .fork = .{ .allocator = allocator, .request = branch } } };
        from(ctx).submit(&request);
        return request.call.fork.result;
    }

    fn proxyListForks(ctx: *anyopaque, allocator: Allocator) api.HistoryError!api.ForkList {
        var request = Request{ .call = .{ .list_forks = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_forks.result;
    }

    fn proxyPlanSwitch(ctx: *anyopaque, allocator: Allocator, fork: []const u8) api.HistoryError!api.RollbackPlan {
        var request = Request{ .call = .{ .plan_switch = .{ .allocator = allocator, .fork = fork } } };
        from(ctx).submit(&request);
        return request.call.plan_switch.result;
    }

    fn proxySwitchTo(ctx: *anyopaque, allocator: Allocator, move: api.SwitchRequest) api.HistoryError!api.SwitchResult {
        var request = Request{ .call = .{ .switch_to = .{ .allocator = allocator, .request = move } } };
        from(ctx).submit(&request);
        return request.call.switch_to.result;
    }

    fn proxyMakeMainLine(ctx: *anyopaque, allocator: Allocator, fork: []const u8) api.HistoryError!api.MakeMainLineResult {
        var request = Request{ .call = .{ .make_main_line = .{ .allocator = allocator, .fork = fork } } };
        from(ctx).submit(&request);
        return request.call.make_main_line.result;
    }

    fn proxyKeepBoth(ctx: *anyopaque, allocator: Allocator, fork: []const u8) api.HistoryError!api.KeepBothResult {
        var request = Request{ .call = .{ .keep_both = .{ .allocator = allocator, .fork = fork } } };
        from(ctx).submit(&request);
        return request.call.keep_both.result;
    }

    fn proxyCompare(ctx: *anyopaque, allocator: Allocator, sides: api.CompareRequest) api.HistoryError!api.Comparison {
        var request = Request{ .call = .{ .compare = .{ .allocator = allocator, .request = sides } } };
        from(ctx).submit(&request);
        return request.call.compare.result;
    }

    fn proxyListAside(ctx: *anyopaque, allocator: Allocator) api.HistoryError!api.AsideList {
        var request = Request{ .call = .{ .list_aside = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_aside.result;
    }

    fn proxyRestoreAside(ctx: *anyopaque, allocator: Allocator, id: []const u8) api.HistoryError!api.RestoreResult {
        var request = Request{ .call = .{ .restore_aside = .{ .allocator = allocator, .id = id } } };
        from(ctx).submit(&request);
        return request.call.restore_aside.result;
    }

    fn proxyDeleteAside(ctx: *anyopaque, allocator: Allocator, id: []const u8) api.HistoryError!api.DeletedAside {
        var request = Request{ .call = .{ .delete_aside = .{ .allocator = allocator, .id = id } } };
        from(ctx).submit(&request);
        return request.call.delete_aside.result;
    }

    fn proxyEval(ctx: *anyopaque, allocator: Allocator, line: api.EvalRequest) api.Error!api.EvalResult {
        var request = Request{ .call = .{ .eval = .{ .allocator = allocator, .request = line } } };
        from(ctx).submit(&request);
        return request.call.eval.result;
    }

    fn proxyRunLua(ctx: *anyopaque, allocator: Allocator, chunk: api.RunLuaRequest) api.Error!api.RunLuaResult {
        var request = Request{ .call = .{ .run_lua = .{ .allocator = allocator, .request = chunk } } };
        from(ctx).submit(&request);
        return request.call.run_lua.result;
    }

    fn proxyGetPublishSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
        var request = Request{ .call = .{ .get_publish_settings = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.get_publish_settings.result;
    }

    fn proxySetPublishSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
        var request = Request{ .call = .{ .set_publish_settings = .{ .json = json } } };
        from(ctx).submit(&request);
        return request.call.set_publish_settings.result;
    }

    fn proxyPlanPublish(ctx: *anyopaque, allocator: Allocator, publish_request: api.PublishRequest) api.PublishError!api.PublishPlan {
        var request = Request{ .call = .{ .plan_publish = .{ .allocator = allocator, .request = publish_request } } };
        from(ctx).submit(&request);
        return request.call.plan_publish.result;
    }

    fn proxyPublish(ctx: *anyopaque, allocator: Allocator, publish_request: api.PublishRequest) api.PublishError!api.PublishReport {
        var request = Request{ .call = .{ .publish = .{ .allocator = allocator, .request = publish_request } } };
        from(ctx).submit(&request);
        return request.call.publish.result;
    }

    fn proxyListPackages(ctx: *anyopaque, allocator: Allocator) api.Error!api.PackageList {
        var request = Request{ .call = .{ .list_packages = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_packages.result;
    }

    fn proxyAddPackage(ctx: *anyopaque, allocator: Allocator, add_request: api.AddPackageRequest) api.PackageError!api.PackageChange {
        var request = Request{ .call = .{ .add_package = .{ .allocator = allocator, .request = add_request } } };
        from(ctx).submit(&request);
        return request.call.add_package.result;
    }

    fn proxyUpdatePackage(ctx: *anyopaque, allocator: Allocator, update_request: api.UpdatePackageRequest) api.PackageError!api.PackageChange {
        var request = Request{ .call = .{ .update_package = .{ .allocator = allocator, .request = update_request } } };
        from(ctx).submit(&request);
        return request.call.update_package.result;
    }

    fn proxyRemovePackage(ctx: *anyopaque, allocator: Allocator, remove_request: api.RemovePackageRequest) api.PackageError!api.PackageChange {
        var request = Request{ .call = .{ .remove_package = .{ .allocator = allocator, .request = remove_request } } };
        from(ctx).submit(&request);
        return request.call.remove_package.result;
    }

    fn proxyListProjectTools(ctx: *anyopaque, allocator: Allocator) api.Error!api.ProjectToolList {
        var request = Request{ .call = .{ .list_project_tools = .{ .allocator = allocator } } };
        from(ctx).submit(&request);
        return request.call.list_project_tools.result;
    }

    fn proxyCallProjectTool(ctx: *anyopaque, allocator: Allocator, call_request: api.CallProjectToolRequest) api.Error!api.ProjectToolResult {
        var request = Request{ .call = .{ .call_project_tool = .{ .allocator = allocator, .request = call_request } } };
        from(ctx).submit(&request);
        return request.call.call_project_tool.result;
    }

    fn proxyPlanetStats(ctx: *anyopaque, allocator: Allocator, stats_request: api.PlanetStatsRequest) api.Error![]api.PlanetStats {
        var request = Request{ .call = .{ .planet_stats = .{ .allocator = allocator, .request = stats_request } } };
        from(ctx).submit(&request);
        return request.call.planet_stats.result;
    }

    fn proxyRegenerateRegion(ctx: *anyopaque, regenerate: api.RegenerateRegionRequest) api.Error!api.RegenerateResult {
        var request = Request{ .call = .{ .regenerate_region = .{ .request = regenerate } } };
        from(ctx).submit(&request);
        return request.call.regenerate_region.result;
    }

    fn proxyEditPlanet(ctx: *anyopaque, change: api.EditPlanetRequest) api.Error!api.EditPlanetResult {
        var request = Request{ .call = .{ .edit_planet = .{ .request = change } } };
        from(ctx).submit(&request);
        return request.call.edit_planet.result;
    }
};

test {
    _ = @import("mailbox_tests.zig");
}
