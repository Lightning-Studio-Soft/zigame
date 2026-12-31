//! The ops contract: every engine capability is ONE function here, and the editor
//! UI, the `zigame` CLI and the MCP server are thin adapters over it
//! (docs/ARCHITECTURE.md "ops is the only place behaviour lives").
//!
//! This file is the shared vocabulary. `ops.zig` implements it over a live
//! `World` + `ComponentRegistry` + project (the `Session`); `mcp/` and `cli/`
//! consume it through the `Ops` interface below, and tests use a stub.
//!
//! The request and result types live in `api/<area>.zig`, one file per area, and
//! the MCP tool table in `api/tool_table.zig`; this file re-exports every public
//! name, so a caller always says `api.<Name>`.
//!
//! Threading: implementations may only be touched from the thread that owns the
//! World. Adapters running on other threads (the MCP listener) get a proxy `Ops`
//! whose calls are queued and executed by the owner's frame loop (see
//! `mailbox.zig`). The contract itself is thread-agnostic.
//!
//! JSON conventions for component fields (used by `spawn`, `set_component`,
//! `get_entity`, the scene files and the exported JSON Schema): keys are the
//! `FieldDescriptor.name`s; values are `float`/`int` → number, `bool` → bool,
//! `vec2`/`vec3`/`vec4`/`color` → arrays of numbers (color is RGBA 0..1), `string`
//! → string, `enum_field` → the variant name as a string, `entity` → the entity
//! id as a number. Unknown keys are errors; omitted keys keep their current (or
//! default) value.
const std = @import("std");
const api_world = @import("api/world.zig");
const api_media = @import("api/media.zig");
const api_play = @import("api/play.zig");
const api_player = @import("api/player.zig");
const api_subtitles = @import("api/subtitles.zig");
const api_colors = @import("api/colors.zig");
const api_screens = @import("api/screens.zig");
const api_systems = @import("api/systems.zig");
const api_agent_model = @import("api/agent_model.zig");
const api_project = @import("api/project.zig");
const api_blender = @import("api/blender.zig");
const api_publish = @import("api/publish.zig");
const api_packages = @import("api/packages.zig");
const api_asset_render = @import("api/asset_render.zig");
const api_frame_report = @import("api/frame_report.zig");
const api_memory_report = @import("api/memory_report.zig");
const api_nav = @import("api/nav.zig");
const api_authoring = @import("api/authoring.zig");
const api_copies = @import("api/copies.zig");
const api_skeleton_body = @import("api/skeleton_body.zig");
const api_ragdolls = @import("api/ragdolls.zig");
const api_posed_bones = @import("api/posed_bones.zig");
const api_worn_shapes = @import("api/worn_shapes.zig");
const api_borrowed_clips = @import("api/borrowed_clips.zig");
const api_entity_batch = @import("api/entity_batch.zig");
const api_play_look = @import("api/play_look.zig");
const api_spawners = @import("api/spawners.zig");
const api_timelines = @import("api/timelines.zig");
const api_effects = @import("api/effects.zig");
const api_remove_file = @import("api/remove_file.zig");
const api_upgrade = @import("api/upgrade.zig");
const tool_table = @import("api/tool_table.zig");

pub const Entity = @import("../ecs/sparse_set.zig").Entity;

pub const Error = error{
    /// Stop the running or paused preview before changing simulation settings.
    PlayInProgress,
    /// Entity, component, scene or file does not exist.
    NotFound,
    /// Component name is not registered.
    InvalidComponent,
    /// Field name or value does not match the component's descriptors.
    InvalidField,
    /// Malformed JSON in a request.
    InvalidJson,
    /// A newer zigame wrote the file: it is neither read nor written over (the
    /// log says its number, and the highest this zigame reads).
    NewerFile,
    /// File system failure (details in the log).
    IoFailed,
    /// The implementation cannot do this (e.g. screenshot without a GPU device).
    NotSupported,
    /// GPU render or readback failed.
    RenderFailed,
    /// The graphics card refused a picture's work, twice (`picture_errors.zig`).
    CardRefused,
    /// `git` is missing or the command failed.
    GitFailed,
    OutOfMemory,
};

// ─── The request and result types, one file per area (`api/`) ───

// api/world.zig
pub const EntitySummary = api_world.EntitySummary;
pub const EntityDetail = api_world.EntityDetail;
pub const SpawnRequest = api_world.SpawnRequest;
pub const SetComponentRequest = api_world.SetComponentRequest;
pub const VariableValue = api_world.VariableValue;
pub const SetVariableRequest = api_world.SetVariableRequest;
pub const LoadMode = api_world.LoadMode;
pub const LoadSceneRequest = api_world.LoadSceneRequest;
pub const SceneInfo = api_world.SceneInfo;
pub const DuplicateSceneRequest = api_world.DuplicateSceneRequest;
pub const RenameSceneRequest = api_world.RenameSceneRequest;
pub const RenameSceneResult = api_world.RenameSceneResult;
pub const DeleteSceneRequest = api_world.DeleteSceneRequest;
pub const TransformMode = api_world.TransformMode;
pub const TransformSpace = api_world.TransformSpace;
pub const TransformRequest = api_world.TransformRequest;
pub const SelectRequest = api_world.SelectRequest;
pub const SelectionResult = api_world.SelectionResult;
pub const PrefabSummary = api_world.PrefabSummary;
pub const MakePrefabRequest = api_world.MakePrefabRequest;
pub const MadePrefab = api_world.MadePrefab;
pub const MakeRagdollRequest = api_world.MakeRagdollRequest;
pub const RagdollPoseRequest = api_world.RagdollPoseRequest;
pub const InstantiateRequest = api_world.InstantiateRequest;
pub const ApplyPrefabRequest = api_world.ApplyPrefabRequest;
pub const AppliedPrefab = api_world.AppliedPrefab;
pub const RevertOverridesRequest = api_world.RevertOverridesRequest;
pub const ReparentRequest = api_world.ReparentRequest;

// api/media.zig
pub const CameraChoice = api_media.CameraChoice;
pub const DebugDraw = api_media.DebugDraw;
pub const late_light = api_media.late_light;
pub const DebugDrawLayer = api_media.DebugDrawLayer;
pub const DebugDrawRequest = api_media.DebugDrawRequest;
pub const DebugView = api_media.DebugView;
pub const DebugViewSeen = api_media.DebugViewSeen;
pub const debug_view_names = api_media.debug_view_names;
pub const max_render_side = api_media.max_render_side;
pub const PathTraced = api_media.PathTraced;
pub const ScreenshotRequest = api_media.ScreenshotRequest;
pub const CaptureRequest = api_media.CaptureRequest;
pub const CaptureProgress = api_media.CaptureProgress;
pub const VideoStatus = api_media.VideoStatus;
pub const CaptureResult = api_media.CaptureResult;
pub const CameraPose = api_media.CameraPose;
pub const PlaySoundRequest = api_media.PlaySoundRequest;
pub const PlayCueRequest = api_media.PlayCueRequest;
pub const AssetKind = api_media.AssetKind;
pub const AssetKindChoice = api_media.AssetKindChoice;
pub const ImportAssetRequest = api_media.ImportAssetRequest;
pub const AssetCredit = api_media.AssetCredit;
pub const ImportAssetsRequest = api_media.ImportAssetsRequest;
pub const ImportedAsset = api_media.ImportedAsset;
pub const SkippedAsset = api_media.SkippedAsset;
pub const ImportAssetsResult = api_media.ImportAssetsResult;
pub const FetchAssetRequest = api_media.FetchAssetRequest;
pub const CreditAssetRequest = api_media.CreditAssetRequest;
pub const MakeSoundRequest = api_media.MakeSoundRequest;
pub const MakeMusicRequest = api_media.MakeMusicRequest;
pub const MadeAudio = api_media.MadeAudio;
// The authoring doors run 6 lacked (`api/authoring.zig`).
pub const AimRequest = api_authoring.AimRequest;
pub const Aimed = api_authoring.Aimed;
pub const PlaceRequest = api_authoring.PlaceRequest;
pub const Copy = api_copies.Copy;
pub const CopiesAround = api_copies.Around;
pub const CopiesRequest = api_copies.CopiesRequest;
pub const Copies = api_copies.Copies;
// A drive through the game in one call (`api/play_look.zig`).
pub const max_look_moments = api_play_look.max_look_moments;
pub const max_look_pictures = api_play_look.max_look_pictures;
pub const max_look_sheet_bytes = api_play_look.max_look_sheet_bytes;
pub const PlayLookFrom = api_play_look.PlayLookFrom;
pub const PlayLookRequest = api_play_look.PlayLookRequest;
pub const PlayMoment = api_play_look.PlayMoment;
pub const PlayLookEvent = api_play_look.PlayLookEvent;
pub const PlayLookLog = api_play_look.PlayLookLog;
pub const PlayLookRead = api_play_look.PlayLookRead;
pub const PlayLookPerf = api_play_look.PlayLookPerf;
pub const PlayLookPicture = api_play_look.PlayLookPicture;
pub const PlayLookRow = api_play_look.PlayLookRow;
pub const PlayLookResult = api_play_look.PlayLookResult;
pub const parseMoment = api_play_look.parseMoment;
pub const parseInputWord = api_play_look.parseInput;

// Many entities in one call (`api/entity_batch.zig`).
pub const GetEntitiesRequest = api_entity_batch.GetEntitiesRequest;
pub const EntitySelector = api_entity_batch.EntitySelector;
pub const SelectorWhy = api_entity_batch.SelectorWhy;
pub const parseSelector = api_entity_batch.parseSelector;
pub const isSelectorKey = api_entity_batch.isSelectorKey;
// A Spawner's burst as ordinary entities (`api/spawners.zig`).
pub const UnpackedSpawner = api_spawners.UnpackedSpawner;
pub const EntityFields = api_entity_batch.EntityFields;
pub const EntitiesRead = api_entity_batch.EntitiesRead;
pub const EditEntitiesRequest = api_entity_batch.EditEntitiesRequest;
pub const EditedEntities = api_entity_batch.EditedEntities;
pub const max_edit_rows = api_entity_batch.max_edit_rows;
pub const max_read_entities = api_entity_batch.max_read_entities;
pub const max_read_components = api_entity_batch.max_read_components;
pub const Placed = api_authoring.Placed;
pub const MakeTextureRequest = api_authoring.MakeTextureRequest;
pub const MadeTexture = api_authoring.MadeTexture;
// Time lines from outside the game (`api/timelines.zig`).
pub const TimelineAnswer = api_timelines.TimelineAnswer;
pub const GetTimelineRequest = api_timelines.GetTimelineRequest;
pub const SetTimelineRequest = api_timelines.SetTimelineRequest;
pub const TimelineEdit = api_timelines.TimelineEdit;
pub const TimelineStripRequest = api_timelines.TimelineStripRequest;
pub const PlayTimelineRequest = api_timelines.PlayTimelineRequest;
pub const max_strip_pictures = api_timelines.max_strip_pictures;
pub const max_strip_side = api_timelines.max_strip_side;
// Effect files: what there is, a new one, a strip of pictures, a baked sheet.
pub const EffectsRequest = api_effects.EffectsRequest;
pub const EffectRow = api_effects.EffectRow;
pub const EffectsReport = api_effects.EffectsReport;
pub const MakeEffectRequest = api_effects.MakeEffectRequest;
pub const MadeEffect = api_effects.MadeEffect;
pub const EffectStripRequest = api_effects.EffectStripRequest;
pub const EffectStripFrame = api_effects.EffectStripFrame;
pub const EffectStrip = api_effects.EffectStrip;
pub const BakeEffectRequest = api_effects.BakeEffectRequest;
pub const BakedEffect = api_effects.BakedEffect;
pub const ImportResult = api_media.ImportResult;
pub const AssetSummary = api_media.AssetSummary;
pub const RemoveAssetRequest = api_media.RemoveAssetRequest;
pub const RemoveFileRequest = api_remove_file.RemoveFileRequest;
pub const RemovedFile = api_remove_file.RemovedFile;
pub const BusVolume = api_media.BusVolume;
pub const SetBusVolumeRequest = api_media.SetBusVolumeRequest;

// api/play.zig
pub const max_step_frames = api_play.max_step_frames;
pub const max_replay_frames = api_play.max_replay_frames;
pub const PlayState = api_play.PlayState;
pub const min_time_scale = api_play.min_time_scale;
pub const max_time_scale = api_play.max_time_scale;
pub const TimeControlsRequest = api_play.TimeControlsRequest;
pub const ErrorPauseKind = api_play.ErrorPauseKind;
pub const ErrorPause = api_play.ErrorPause;
pub const PlayFromHereRequest = api_play.PlayFromHereRequest;
pub const LogLine = api_play.LogLine;
pub const InputKind = api_play.InputKind;
pub const InputPhase = api_play.InputPhase;
pub const RumbleRequest = api_play.RumbleRequest;
pub const RumbleResult = api_play.RumbleResult;
pub const ControllersRequest = api_play.ControllersRequest;
pub const JoinAsk = api_play.JoinAsk;
pub const ControllerInfo = api_play.ControllerInfo;
pub const ControllersResult = api_play.ControllersResult;
pub const KeyboardHand = api_play.KeyboardHand;
pub const ControlDevice = api_player.ControlDevice;
pub const ControlWay = api_player.ControlWay;
pub const PlayerSettingsReset = api_player.PlayerSettingsReset;
pub const PlayerSettingsRequest = api_player.PlayerSettingsRequest;
pub const ControlRow = api_player.ControlRow;
pub const PlayerOption = api_player.PlayerOption;
pub const PlayerSettings = api_player.PlayerSettings;
pub const SubtitlesPlace = api_subtitles.SubtitlesPlace;
pub const SubtitlesRequest = api_subtitles.SubtitlesRequest;
pub const SubtitleLine = api_subtitles.SubtitleLine;
pub const SubtitleSound = api_subtitles.SubtitleSound;
pub const SubtitleSpeaker = api_subtitles.SubtitleSpeaker;
pub const Subtitles = api_subtitles.Subtitles;
pub const ColorEyes = api_colors.ColorEyes;
pub const ColorArea = api_colors.ColorArea;
pub const ColorPair = api_colors.ColorPair;
pub const ColorblindRequest = api_colors.ColorblindRequest;
pub const ColorblindReport = api_colors.ColorblindReport;
pub const InjectInputRequest = api_play.InjectInputRequest;
pub const StateRequest = api_play.StateRequest;
pub const StateResult = api_play.StateResult;
pub const EventFilter = api_play.EventFilter;
pub const EventRecord = api_play.EventRecord;
pub const ProbeRequest = api_play.ProbeRequest;
pub const ProbeResult = api_play.ProbeResult;
pub const TestRunRequest = api_play.TestRunRequest;
pub const TestOutcome = api_play.TestOutcome;
pub const TestCaseResult = api_play.TestCaseResult;
pub const TestRunResult = api_play.TestRunResult;
pub const BenchRequest = api_play.BenchRequest;
pub const BenchSystem = api_play.BenchSystem;
pub const BenchResult = api_play.BenchResult;
pub const Budget = api_play.Budget;
pub const BudgetReading = api_play.BudgetReading;
pub const BaselineVerdict = api_play.BaselineVerdict;
pub const max_bench_runs = api_play.max_bench_runs;
pub const max_bench_frames = api_play.max_bench_frames;
pub const PerfSystem = api_play.PerfSystem;
pub const PerfWarning = api_play.PerfWarning;
pub const PerfResult = api_play.PerfResult;
pub const PerfReportRequest = api_frame_report.PerfReportRequest;
pub const PerfReport = api_frame_report.PerfReport;
pub const default_perf_frames = api_frame_report.default_perf_frames;
pub const MemoryReportRequest = api_memory_report.MemoryReportRequest;
pub const MemoryReport = api_memory_report.MemoryReport;
pub const default_memory_frames = api_memory_report.default_memory_frames;
pub const GpuTimes = api_play.GpuTimes;
pub const GpuPassTime = api_play.GpuPassTime;
pub const SnapshotRequest = api_play.SnapshotRequest;
pub const ReplayRequest = api_play.ReplayRequest;
pub const ReplayResult = api_play.ReplayResult;
pub const SnapshotSummary = api_play.SnapshotSummary;
pub const ReplaySummary = api_play.ReplaySummary;
pub const EvalRequest = api_play.EvalRequest;
pub const EvalResult = api_play.EvalResult;
pub const RunLuaRequest = api_play.RunLuaRequest;
pub const LuaChangeKind = api_play.LuaChangeKind;
pub const LuaChange = api_play.LuaChange;
pub const LuaKept = api_play.LuaKept;
pub const RunLuaResult = api_play.RunLuaResult;

// api/screens.zig
pub const InputActionKind = api_screens.InputActionKind;
pub const InputAction = api_screens.InputAction;
pub const InputContextInfo = api_screens.InputContextInfo;
pub const InputContextChange = api_screens.InputContextChange;
pub const SetInputMapRequest = api_screens.SetInputMapRequest;
pub const ScreenInfo = api_screens.ScreenInfo;
pub const ShowScreenRequest = api_screens.ShowScreenRequest;
pub const HideScreenRequest = api_screens.HideScreenRequest;
pub const ScreenWidget = api_screens.ScreenWidget;
pub const LayoutFinding = api_screens.LayoutFinding;
pub const ScreenLayout = api_screens.ScreenLayout;
pub const ScreenList = api_screens.ScreenList;
pub const ScreenLayoutRequest = api_screens.ScreenLayoutRequest;
pub const windowSize = api_screens.windowSize;
pub const ScreenCheckRequest = api_screens.ScreenCheckRequest;
pub const ScreenFault = api_screens.ScreenFault;
pub const ScreenCheck = api_screens.ScreenCheck;
pub const SetArtStyleRequest = api_screens.SetArtStyleRequest;
/// **`edit_trail`'s request** (docs/HISTORY.md → "The edit trail"): the
/// entries after `since` (0: every kept one), held to `max_chars` of rows
/// (null: the lean answer's `answer_budget.rows_chars`).
pub const EditTrailRequest = struct {
    since: u64 = 0,
    max_chars: ?usize = null,
};
pub const SetThemeRequest = api_screens.SetThemeRequest;
pub const FontEntry = api_screens.FontEntry;
pub const StringEntry = api_screens.StringEntry;
pub const TagColor = api_screens.TagColor;
pub const TagColorRequest = api_screens.TagColorRequest;
pub const SetStringRequest = api_screens.SetStringRequest;
pub const SaveGameRequest = api_screens.SaveGameRequest;
pub const SaveSummary = api_screens.SaveSummary;

// api/systems.zig
// api/agent_model.zig
pub const AgentModelRequest = api_agent_model.AgentModelRequest;
pub const AgentModelChoice = api_agent_model.AgentModelChoice;

pub const PlanetStatsRequest = api_systems.PlanetStatsRequest;
pub const PlanetKind = api_systems.PlanetKind;
pub const PlanetStats = api_systems.PlanetStats;
pub const PlanetSpace = api_systems.PlanetSpace;
pub const RegenerateRegionRequest = api_systems.RegenerateRegionRequest;
pub const RegenerateResult = api_systems.RegenerateResult;
pub const PlanetEditOp = api_systems.PlanetEditOp;
pub const PlanetEditShape = api_systems.PlanetEditShape;
pub const EditPlanetRequest = api_systems.EditPlanetRequest;
pub const EditPlanetResult = api_systems.EditPlanetResult;
pub const FighterFramesRequest = api_systems.FighterFramesRequest;
pub const MoveFrames = api_systems.MoveFrames;
pub const FighterFramesResult = api_systems.FighterFramesResult;
pub const BakeVatRequest = api_systems.BakeVatRequest;
pub const BakedClip = api_systems.BakedClip;
pub const BakeVatResult = api_systems.BakeVatResult;
// `render_asset` (docs/ASSETS.md → "The engine's own views").
pub const RenderAssetRequest = api_asset_render.RenderAssetRequest;
pub const RenderAssetResult = api_asset_render.RenderAssetResult;
pub const AssetMaterial = api_asset_render.AssetMaterial;
pub const AssetSkin = api_asset_render.AssetSkin;
pub const AssetMorph = api_asset_render.AssetMorph;
pub const AssetClip = api_asset_render.AssetClip;
pub const NetModel = api_systems.NetModel;
pub const NetSimulateRequest = api_systems.NetSimulateRequest;
pub const NetSimulateResult = api_systems.NetSimulateResult;
pub const NetPeerStatus = api_systems.NetPeerStatus;
pub const NetActions = api_systems.NetActions;
pub const NetCues = api_systems.NetCues;
pub const NetHits = api_systems.NetHits;
pub const NetStatus = api_systems.NetStatus;
pub const JudgedShotsRequest = api_systems.JudgedShotsRequest;
pub const WhoIsToldRequest = api_systems.WhoIsToldRequest;
pub const GameNetworkAnswer = api_systems.GameNetworkAnswer;
pub const CrowdStat = api_systems.CrowdStat;
pub const crowd_phase_names = api_systems.crowd_phase_names;
pub const CrowdStats = api_systems.CrowdStats;
pub const ClothStat = api_systems.ClothStat;
pub const ClothStats = api_systems.ClothStats;
pub const AnimationStatesRequest = api_systems.AnimationStatesRequest;
pub const AnimationStateRow = api_systems.AnimationStateRow;
pub const AnimationStateParameter = api_systems.AnimationStateParameter;
pub const AnimationStateTaken = api_systems.AnimationStateTaken;
pub const AnimationStatesReport = api_systems.AnimationStatesReport;
pub const AnimationGraphRequest = api_systems.AnimationGraphRequest;
pub const AnimationGraphResult = api_systems.AnimationGraphResult;
pub const LimbStat = api_systems.LimbStat;
pub const LimbStats = api_systems.LimbStats;
// Creature checks (docs/ASSETS.md)
const creature = @import("api/creature.zig");
pub const CreatureRequest = creature.Request;
pub const CreatureResult = creature.Result;
// Navigation (docs/NAVIGATION.md → "Seeing it"): api/nav.zig
pub const NavReportRequest = api_nav.NavReportRequest;
pub const NavMapRequest = api_nav.NavMapRequest;
pub const NavMap = api_nav.NavMap;
pub const NavReport = api_nav.NavReport;
pub const nav_states = api_nav.nav_states;
pub const nav_link_kinds = api_nav.nav_link_kinds;
pub const NavMeshRow = api_nav.NavMeshRow;
pub const max_nav_islands = api_nav.max_nav_islands;
pub const NavIslandRow = api_nav.NavIslandRow;
pub const NavAgentRow = api_nav.NavAgentRow;
pub const NavPlaceRow = api_nav.NavPlaceRow;
pub const NavRouteRequest = api_nav.NavRouteRequest;
pub const NavRoute = api_nav.NavRoute;
pub const NavCorner = api_nav.NavCorner;
// `make_body`, `get_body` (docs/PHYSICS.md → "A body from a skeleton").
pub const MakeBodyRequest = api_skeleton_body.MakeBodyRequest;
pub const GetBodyRequest = api_skeleton_body.GetBodyRequest;
pub const BodyPart = api_skeleton_body.BodyPart;
pub const BodyProblem = api_skeleton_body.BodyProblem;
pub const BodyReport = api_skeleton_body.BodyReport;
// `ragdoll_stats` (docs/PHYSICS.md → "A character that falls").
pub const RagdollStat = api_ragdolls.RagdollStat;
pub const RagdollStats = api_ragdolls.RagdollStats;
// `pose_bones` (docs/RENDERING.md → "Bones turned by hand").
pub const PoseBonesRequest = api_posed_bones.PoseBonesRequest;
pub const PoseBonesReport = api_posed_bones.PoseBonesReport;
pub const TurnedBone = api_posed_bones.TurnedBone;
pub const StandingBone = api_posed_bones.StandingBone;
pub const LimbTo = api_posed_bones.LimbTo;

// `blend_shapes` (docs/RENDERING.md → "Animation" → "Morph targets").
pub const BlendShapesRequest = api_worn_shapes.BlendShapesRequest;
pub const BlendShapesReport = api_worn_shapes.BlendShapesReport;
pub const ShapeWorn = api_worn_shapes.ShapeWorn;
// `borrow_clips` (docs/RENDERING.md → "Clips from another model").
pub const BorrowClipsRequest = api_borrowed_clips.BorrowClipsRequest;
pub const BorrowClipsReport = api_borrowed_clips.BorrowClipsReport;
pub const BorrowedClip = api_borrowed_clips.BorrowedClip;
pub const ClipLender = api_borrowed_clips.ClipLender;
pub const FollowedBone = api_borrowed_clips.FollowedBone;
pub const CrowdSpawnRequest = api_systems.CrowdSpawnRequest;
pub const CrowdSpawnResult = api_systems.CrowdSpawnResult;
pub const CrowdDamageRequest = api_systems.CrowdDamageRequest;
pub const CrowdDamageResult = api_systems.CrowdDamageResult;
pub const CrowdQueryRequest = api_systems.CrowdQueryRequest;
pub const CrowdUnit = api_systems.CrowdUnit;
pub const CrowdQueryResult = api_systems.CrowdQueryResult;

// api/project.zig
pub const Severity = api_project.Severity;
pub const Diagnostic = api_project.Diagnostic;
pub const CheckResult = api_project.CheckResult;
pub const CheckpointKind = api_project.CheckpointKind;
pub const CheckpointRequest = api_project.CheckpointRequest;
pub const CheckpointResult = api_project.CheckpointResult;
pub const CheckpointPicture = api_project.CheckpointPicture;
pub const PlayChangeKind = api_project.PlayChangeKind;
pub const PlayChange = api_project.PlayChange;
pub const PlayChangeList = api_project.PlayChangeList;
pub const KeptPlayChanges = api_project.KeptPlayChanges;
pub const NativeBuildRequest = api_project.NativeBuildRequest;
pub const NativeComponent = api_project.NativeComponent;
pub const NativeBuildResult = api_project.NativeBuildResult;
pub const AgentGuideState = api_project.AgentGuideState;
pub const AgentFilesResult = api_project.AgentFilesResult;
pub const HistoryKind = api_project.HistoryKind;
pub const HistoryDirection = api_project.HistoryDirection;
pub const HistoryStack = api_project.HistoryStack;
pub const historyStack = api_project.historyStack;
pub const historyKindWord = api_project.historyKindWord;
pub const HistoryFileChange = api_project.HistoryFileChange;
pub const Checkpoint = api_project.Checkpoint;
pub const HistoryLog = api_project.HistoryLog;
pub const HistoryOptions = api_project.HistoryOptions;
pub const DeletedChoice = api_project.DeletedChoice;
pub const DirtyChoice = api_project.DirtyChoice;
pub const RollbackChoices = api_project.RollbackChoices;
pub const RollbackPlan = api_project.RollbackPlan;
pub const RollbackResult = api_project.RollbackResult;
pub const Version = api_project.Version;
pub const VersionList = api_project.VersionList;
pub const Fork = api_project.Fork;
pub const ForkList = api_project.ForkList;
pub const SwitchResult = api_project.SwitchResult;
pub const MakeMainLineResult = api_project.MakeMainLineResult;
pub const KeepBothResult = api_project.KeepBothResult;
pub const AsideFile = api_project.AsideFile;
pub const AsideSet = api_project.AsideSet;
pub const AsideList = api_project.AsideList;
pub const DeletedAside = api_project.DeletedAside;
pub const RestoreResult = api_project.RestoreResult;
pub const FileDiff = api_project.FileDiff;
pub const Comparison = api_project.Comparison;
pub const SceneDiff = api_project.SceneDiff;
pub const SceneEntityRef = api_project.SceneEntityRef;
pub const SceneEntityChange = api_project.SceneEntityChange;
pub const SceneFieldChange = api_project.SceneFieldChange;
pub const HistoryError = api_project.HistoryError;
pub const RollbackRequest = api_project.RollbackRequest;
pub const SaveVersionRequest = api_project.SaveVersionRequest;
pub const ForkRequest = api_project.ForkRequest;
pub const SwitchRequest = api_project.SwitchRequest;
pub const CompareRequest = api_project.CompareRequest;

// api/blender.zig
pub const BlenderSource = api_blender.BlenderSource;
pub const ArtFile = api_blender.ArtFile;
pub const BlenderJobState = api_blender.BlenderJobState;
pub const BlenderJob = api_blender.BlenderJob;
pub const BlenderStatusRequest = api_blender.BlenderStatusRequest;
pub const BlenderStatus = api_blender.BlenderStatus;
pub const BlenderSetupRequest = api_blender.BlenderSetupRequest;
pub const BlenderSetupResult = api_blender.BlenderSetupResult;
pub const BlenderRunRequest = api_blender.BlenderRunRequest;
pub const BlenderMode = api_blender.BlenderMode;
pub const BlenderRunResult = api_blender.BlenderRunResult;
pub const BlenderRenderRequest = api_blender.BlenderRenderRequest;
pub const BlenderRenderResult = api_blender.BlenderRenderResult;
pub const BlenderExportRequest = api_blender.BlenderExportRequest;
pub const BlenderExportResult = api_blender.BlenderExportResult;
pub const BlenderStagesRequest = api_blender.BlenderStagesRequest;
pub const BlenderStageParam = api_blender.BlenderStageParam;
pub const BlenderStageInfo = api_blender.BlenderStageInfo;
pub const BlenderStagesResult = api_blender.BlenderStagesResult;
pub const ArtCheckKind = api_blender.ArtCheckKind;
/// What `how_to` is asked (`knowhow/answer.zig` answers).
pub const HowToRequest = struct {
    /// The question in plain words, or names: `Trigger`,
    /// `zigame.physics.raycast`, `zigame.ui`.
    about: []const u8,
    /// More hits, each with its whole text.
    detail: bool = false,
};
pub const ArtCheckRequest = api_blender.ArtCheckRequest;
pub const ArtCheckResult = api_blender.ArtCheckResult;

// api/publish.zig
// api/upgrade.zig
pub const UpgradeAction = api_upgrade.UpgradeAction;
pub const UpgradeRequest = api_upgrade.UpgradeRequest;
pub const BehaviourRequest = api_upgrade.BehaviourRequest;
pub const SampleSavesRequest = api_upgrade.SampleSavesRequest;
pub const PublishWorkflowRequest = api_publish.PublishWorkflowRequest;
pub const PublishWorkflowResult = api_publish.PublishWorkflowResult;
pub const PublishBump = api_publish.PublishBump;
pub const PublishTarget = api_publish.PublishTarget;
pub const PublishRequest = api_publish.PublishRequest;
pub const PublishArtefactKind = api_publish.PublishArtefactKind;
pub const PublishArtefact = api_publish.PublishArtefact;
pub const PublishSigned = api_publish.PublishSigned;
pub const PublishSkip = api_publish.PublishSkip;
pub const PublishReport = api_publish.PublishReport;
pub const ButlerState = api_publish.ButlerState;
pub const PublishTargetPlan = api_publish.PublishTargetPlan;
pub const PublishPlan = api_publish.PublishPlan;
pub const UploadRequest = api_publish.UploadRequest;
pub const UploadPush = api_publish.UploadPush;
pub const ConnectRequest = api_publish.ConnectRequest;
pub const ConnectReport = api_publish.ConnectReport;
pub const UploadReport = api_publish.UploadReport;
pub const PublishError = api_publish.PublishError;

// api/packages.zig
pub const PackageState = api_packages.PackageState;
pub const PackageInfo = api_packages.PackageInfo;
pub const PackageList = api_packages.PackageList;
pub const PackageFailure = api_packages.PackageFailure;
pub const AddPackageRequest = api_packages.AddPackageRequest;
pub const UpdatePackageRequest = api_packages.UpdatePackageRequest;
pub const RemovePackageRequest = api_packages.RemovePackageRequest;
pub const PackageChange = api_packages.PackageChange;
pub const PackageError = api_packages.PackageError;
pub const project_tool_prefix = api_packages.project_tool_prefix;
pub const ProjectTool = api_packages.ProjectTool;
pub const ProjectToolProblem = api_packages.ProjectToolProblem;
pub const ProjectToolList = api_packages.ProjectToolList;
pub const CallProjectToolRequest = api_packages.CallProjectToolRequest;
pub const ProjectToolResult = api_packages.ProjectToolResult;
pub const AlwaysAllowed = api_packages.AlwaysAllowed;
pub const PermissionList = api_packages.PermissionList;
pub const AlwaysDenied = api_packages.AlwaysDenied;
pub const PermissionKind = api_packages.PermissionKind;
pub const PermissionRule = api_packages.PermissionRule;
pub const PermissionAdded = api_packages.PermissionAdded;
pub const BypassAnswer = api_packages.BypassAnswer;
// ─── Tripo on the person's own account: `api/tripo.zig` ───────────
const api_tripo = @import("api/tripo.zig");
pub const TripoPicturesRequest = api_tripo.TripoPicturesRequest;
pub const TripoGenerateRequest = api_tripo.TripoGenerateRequest;
pub const TripoFinding = api_tripo.TripoFinding;
pub const TripoSend = api_tripo.TripoSend;
pub const TripoPlanResult = api_tripo.TripoPlanResult;
pub const TripoJobRequest = api_tripo.TripoJobRequest;
pub const TripoImportRequest = api_tripo.TripoImportRequest;
pub const TripoCleanRequest = api_tripo.TripoCleanRequest;
pub const TripoCleanStats = api_tripo.TripoCleanStats;
pub const TripoViews = api_tripo.TripoViews;
pub const TripoJobResult = api_tripo.TripoJobResult;
pub const TripoJobRow = api_tripo.TripoJobRow;
pub const TripoJobsResult = api_tripo.TripoJobsResult;
pub const TripoPresetRow = api_tripo.TripoPresetRow;

// ─── Lanes ─────────────────────────────────────────
const api_lanes = @import("api/lanes.zig");
pub const LaneWorkerState = api_lanes.LaneWorkerState;
pub const LaneWorkerStatus = api_lanes.LaneWorkerStatus;
pub const LaneWorkers = api_lanes.LaneWorkers;
pub const LanePicture = api_lanes.LanePicture;
pub const LaneNewRequest = api_lanes.LaneNewRequest;
pub const LaneRmRequest = api_lanes.LaneRmRequest;
pub const LaneRow = api_lanes.LaneRow;
pub const LaneAnswer = api_lanes.LaneAnswer;
pub const LaneKeepRequest = api_lanes.LaneKeepRequest;
pub const LaneKeepAnswer = api_lanes.LaneKeepAnswer;
pub const LaneList = api_lanes.LaneList;

const api_merge_lane = @import("api/merge_lane.zig");
pub const MergeSide = api_merge_lane.MergeSide;
pub const MergeChoice = api_merge_lane.MergeChoice;
pub const MergeLaneRequest = api_merge_lane.MergeLaneRequest;
pub const MergeChange = api_merge_lane.MergeChange;
pub const MergeConflict = api_merge_lane.MergeConflict;
pub const MergeRenumbered = api_merge_lane.MergeRenumbered;
pub const MergeEntity = api_merge_lane.MergeEntity;
pub const MergeLaneAnswer = api_merge_lane.MergeLaneAnswer;

fn mergeLaneUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: MergeLaneRequest) Error!MergeLaneAnswer {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn laneNewUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: LaneNewRequest) Error!LaneAnswer {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}
fn laneLsUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator) Error!LaneList {
    _ = ctx;
    _ = allocator;
    return error.NotSupported;
}
fn laneStopUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8) Error!LaneAnswer {
    _ = ctx;
    _ = allocator;
    _ = name;
    return error.NotSupported;
}
fn laneRmUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: LaneRmRequest) Error!LaneAnswer {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}
fn laneKeepUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: LaneKeepRequest) Error!LaneKeepAnswer {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

/// Release an answer's arena, made by `newArena`.
pub fn freeArena(arena: *std.heap.ArenaAllocator) void {
    const child = arena.child_allocator;
    arena.deinit();
    child.destroy(arena);
}

/// An arena for an answer, allocated with the caller's allocator.
pub fn newArena(allocator: std.mem.Allocator) error{OutOfMemory}!*std.heap.ArenaAllocator {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    return arena;
}

// ─── The vtable's defaults: an implementation without the op answers NotSupported ───

/// `eval` for an implementation that has no Lua (the MCP stub's default).
fn evalUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: EvalRequest) Error!EvalResult {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

/// `run_lua` for an implementation that has no Lua (the MCP stub's default).
fn runLuaUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: RunLuaRequest) Error!RunLuaResult {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn publishSettingsUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8 {
    _ = ctx;
    _ = allocator;
    return error.NotSupported;
}

fn setPublishSettingsUnsupported(ctx: *anyopaque, json: []const u8) Error!void {
    _ = ctx;
    _ = json;
    return error.NotSupported;
}

fn planPublishUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: PublishRequest) PublishError!PublishPlan {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn publishUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: PublishRequest) PublishError!PublishReport {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn uploadUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: UploadRequest) PublishError!UploadReport {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn connectUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: ConnectRequest) PublishError!ConnectReport {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn listPackagesUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator) Error!PackageList {
    _ = ctx;
    _ = allocator;
    return error.NotSupported;
}

fn addPackageUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: AddPackageRequest) PackageError!PackageChange {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn updatePackageUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: UpdatePackageRequest) PackageError!PackageChange {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn removePackageUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: RemovePackageRequest) PackageError!PackageChange {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn listProjectToolsUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator) Error!ProjectToolList {
    _ = ctx;
    _ = allocator;
    return error.NotSupported;
}

fn planetStatsUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: PlanetStatsRequest) Error![]PlanetStats {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn regenerateRegionUnsupported(ctx: *anyopaque, request: RegenerateRegionRequest) Error!RegenerateResult {
    _ = ctx;
    _ = request;
    return error.NotSupported;
}

fn editPlanetUnsupported(ctx: *anyopaque, request: EditPlanetRequest) Error!EditPlanetResult {
    _ = ctx;
    _ = request;
    return error.NotSupported;
}

fn callProjectToolUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: CallProjectToolRequest) Error!ProjectToolResult {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn listPermissionsUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator) Error!PermissionList {
    _ = ctx;
    _ = allocator;
    return error.NotSupported;
}

fn resetPermissionsUnsupported(ctx: *anyopaque) Error!u32 {
    _ = ctx;
    return error.NotSupported;
}

fn addPermissionUnsupported(ctx: *anyopaque, rule: PermissionRule) Error!PermissionAdded {
    _ = ctx;
    _ = rule;
    return error.NotSupported;
}

fn removePermissionUnsupported(ctx: *anyopaque, rule: PermissionRule) Error!bool {
    _ = ctx;
    _ = rule;
    return error.NotSupported;
}

fn setPermissionBypassUnsupported(ctx: *anyopaque, on: bool) Error!BypassAnswer {
    _ = ctx;
    _ = on;
    return error.NotSupported;
}

fn importAssetsUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: ImportAssetsRequest) Error!ImportAssetsResult {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn fetchAssetUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: FetchAssetRequest) Error!ImportAssetsResult {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn creditAssetUnsupported(ctx: *anyopaque, request: CreditAssetRequest) Error!void {
    _ = ctx;
    _ = request;
    return error.NotSupported;
}

// Tripo: unsupported outside a project session.
fn tripoPicturesUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: TripoPicturesRequest) Error!TripoPlanResult {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn tripoGenerateUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: TripoGenerateRequest) Error!TripoPlanResult {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn tripoJobUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: TripoJobRequest) Error!TripoJobResult {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn tripoImportUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: TripoImportRequest) Error!TripoJobResult {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn tripoCleanUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: TripoCleanRequest) Error!TripoJobResult {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn tripoJobsUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator) Error!TripoJobsResult {
    _ = ctx;
    _ = allocator;
    return error.NotSupported;
}

fn makeSoundUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: MakeSoundRequest) Error!MadeAudio {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn makeMusicUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: MakeMusicRequest) Error!MadeAudio {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn aimUnsupported(ctx: *anyopaque, request: AimRequest) Error!Aimed {
    _ = ctx;
    _ = request;
    return error.NotSupported;
}

/// A host with no input map of its own names no contexts.
fn noInputContexts(ctx: *anyopaque, allocator: std.mem.Allocator) Error![]InputContextInfo {
    _ = ctx;
    return allocator.alloc(InputContextInfo, 0);
}

fn unpackSpawnerUnsupported(ctx: *anyopaque, entity: Entity) Error!UnpackedSpawner {
    _ = ctx;
    _ = entity;
    return error.NotSupported;
}

fn playLookUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: PlayLookRequest) Error!PlayLookResult {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn getEntitiesUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: GetEntitiesRequest) Error!EntitiesRead {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn editEntitiesUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: EditEntitiesRequest) Error!EditedEntities {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn removeFileUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: RemoveFileRequest) Error!RemovedFile {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn copiesUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: CopiesRequest) Error!Copies {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn placeUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: PlaceRequest) Error!Placed {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn makeTextureUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: MakeTextureRequest) Error!MadeTexture {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

fn timelineUnsupported(comptime Request: type) fn (*anyopaque, std.mem.Allocator, Request) Error!TimelineAnswer {
    return struct {
        fn answer(_: *anyopaque, _: std.mem.Allocator, _: Request) Error!TimelineAnswer {
            return error.NotSupported;
        }
    }.answer;
}

fn effectsUnsupported(_: *anyopaque, _: std.mem.Allocator, _: EffectsRequest) Error!EffectsReport {
    return error.NotSupported;
}

fn makeEffectUnsupported(_: *anyopaque, _: std.mem.Allocator, _: MakeEffectRequest) Error!MadeEffect {
    return error.NotSupported;
}

fn effectStripUnsupported(_: *anyopaque, _: std.mem.Allocator, _: EffectStripRequest) Error!EffectStrip {
    return error.NotSupported;
}

fn bakeEffectUnsupported(_: *anyopaque, _: std.mem.Allocator, _: BakeEffectRequest) Error!BakedEffect {
    return error.NotSupported;
}

/// The interface. `ctx` is the implementation's state; results allocated with the
/// passed allocator are owned by the caller (free with `freeSlice`-style helpers on
/// the implementation, or an arena).
pub const Ops = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        listEntities: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]EntitySummary,
        getEntity: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, entity: Entity) Error!EntityDetail,
        spawn: *const fn (ctx: *anyopaque, request: SpawnRequest) Error!Entity,
        setComponent: *const fn (ctx: *anyopaque, request: SetComponentRequest) Error!void,
        removeComponent: *const fn (ctx: *anyopaque, entity: Entity, component: []const u8) Error!void,
        rename: *const fn (ctx: *anyopaque, entity: Entity, name: []const u8) Error!void,
        destroy: *const fn (ctx: *anyopaque, entity: Entity) Error!void,
        loadScene: *const fn (ctx: *anyopaque, path: []const u8) Error!void,
        saveScene: *const fn (ctx: *anyopaque, path: []const u8) Error!void,
        /// The open world as its scene file would hold it, written nowhere
        /// (`zigame://scene`). Caller frees with `allocator`.
        sceneJson: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        // ─── Several scenes ────────────────────────────────────────
        /// `load_scene` with a mode: replace, additive or unload.
        loadSceneWith: *const fn (ctx: *anyopaque, request: LoadSceneRequest) Error!void,
        /// Every scene file and which are loaded (caller frees).
        listScenes: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]SceneInfo,
        /// Write an empty scene file.
        createScene: *const fn (ctx: *anyopaque, path: []const u8) Error!void,
        /// Copy a scene file.
        duplicateScene: *const fn (ctx: *anyopaque, request: DuplicateSceneRequest) Error!void,
        /// Move a scene file and rewrite every reference to it.
        renameScene: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: RenameSceneRequest) Error!RenameSceneResult,
        /// Delete a scene file (refused while it is used). Never an MCP tool.
        deleteScene: *const fn (ctx: *anyopaque, request: DeleteSceneRequest) Error!void,
        /// `project.json` `default_scene`: what the game opens with.
        setStartScene: *const fn (ctx: *anyopaque, path: []const u8) Error!void,
        /// Where a new root entity goes; live session state.
        setActiveScene: *const fn (ctx: *anyopaque, path: []const u8) Error!void,
        screenshot: *const fn (ctx: *anyopaque, request: ScreenshotRequest) Error!void,
        /// A full-resolution still, or a replay as an image sequence (docs/RENDERING.md → "Capture").
        capture: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: CaptureRequest) Error!CaptureResult,
        playSound: *const fn (ctx: *anyopaque, request: PlaySoundRequest) Error!void,
        playCue: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: PlayCueRequest) Error![]u8,
        /// Write one of the game's variables (`Variables`, docs/PROJECT_FORMAT.md).
        setVariable: *const fn (ctx: *anyopaque, request: SetVariableRequest) Error!void,
        /// Every game variable with its value and description (caller frees).
        getVariables: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]VariableValue,
        /// Make a `Spawner` produce one copy right now, whatever its clock and
        /// its caps say about the next interval (docs/PROJECT_FORMAT.md).
        spawnNow: *const fn (ctx: *anyopaque, entity: Entity) Error!Entity,
        /// A Spawner's burst made now as ordinary entities, its burst set to 0
        /// (`spawner_ops.zig`; stopped only, else `refused`).
        unpackSpawner: *const fn (ctx: *anyopaque, entity: Entity) Error!UnpackedSpawner = unpackSpawnerUnsupported,
        /// Set one mix bus's volume (docs/AUDIO.md -> "Buses").
        setBusVolume: *const fn (ctx: *anyopaque, request: SetBusVolumeRequest) Error!void,
        /// Every mix bus with its volume, in mixer order (caller frees).
        getBuses: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]BusVolume,
        /// Every named action with what is bound to it (docs/PROJECT_FORMAT.md).
        getInputMap: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]InputAction,
        /// Every context the input map names, and which are on.
        getInputContexts: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]InputContextInfo = noInputContexts,
        /// Rebind one action, in `project.json` and in the live session.
        setInputMap: *const fn (ctx: *anyopaque, request: SetInputMapRequest) Error!void,
        /// Write the game's state (variables + `Persist` entities) to a slot.
        saveGame: *const fn (ctx: *anyopaque, request: SaveGameRequest) Error!void,
        /// Read a slot back into the live world.
        loadGame: *const fn (ctx: *anyopaque, slot: []const u8) Error!void,
        /// Every slot in `saves/` (caller frees) — the title screen's picker.
        listSaves: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]SaveSummary,
        /// Show one of the scene's screens (docs/UI.md).
        showScreen: *const fn (ctx: *anyopaque, request: ShowScreenRequest) Error!void,
        /// Take one down; an empty name takes the front one.
        hideScreen: *const fn (ctx: *anyopaque, request: HideScreenRequest) Error!void,
        /// Every screen the scene lists, and which are up (caller frees).
        getScreens: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]ScreenInfo,
        /// One screen laid out for a window size, with the layout findings.
        screenLayout: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: ScreenLayoutRequest) Error!ScreenLayout,
        /// Every screen in every window and language, and what is wrong with it.
        screenCheck: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: ScreenCheckRequest) Error!ScreenCheck,
        /// The project's theme as one JSON object (caller frees).
        getTheme: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// Every face a theme, style, Text or Label can name: the engine's, the
        /// project's own and the ones zigame bundles (caller frees each string).
        listFonts: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]FontEntry,
        /// Canonical game window defaults as JSON (caller frees).
        getWindowSettings: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// Overlay window fields in project.json; null resets a field.
        setWindowSettings: *const fn (ctx: *anyopaque, json: []const u8) Error!void,
        /// Saved physics mode, gravity and collision matrix (caller frees).
        getPhysicsSettings: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// Saved bus names and starting gains, including built-in defaults.
        getAudioSettings: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// Persist a partial bus map and replace the stopped preview mixer.
        setAudioSettings: *const fn (ctx: *anyopaque, json: []const u8) Error!void,
        /// Saved post-processing defaults as JSON (caller frees).
        getRenderingSettings: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// Validate and save a rendering patch; camera overrides keep priority.
        setRenderingSettings: *const fn (ctx: *anyopaque, json: []const u8) Error!void,
        /// Saved game version, author and icon path as JSON (caller frees).
        getMetadataSettings: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// Validate metadata and the icon file before atomically saving a patch.
        setMetadataSettings: *const fn (ctx: *anyopaque, json: []const u8) Error!void,
        /// Validate and save a settings patch, then replace the stopped simulation.
        setPhysicsSettings: *const fn (ctx: *anyopaque, json: []const u8) Error!void,
        /// The gizmo's snapping steps (`editor.snap`) as JSON, defaults filled in.
        getSnapSettings: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// Validate and save a partial `editor.snap`; null resets a field.
        setSnapSettings: *const fn (ctx: *anyopaque, json: []const u8) Error!void,
        /// The scene's `Environment` and the sun a preset turns, as JSON (caller frees).
        getEnvironment: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// `{"preset": …, "environment": {…}}`: a sun preset and/or fields.
        setEnvironment: *const fn (ctx: *anyopaque, json: []const u8) Error!void,
        /// The project's art style and every style the engine draws, as JSON
        /// (caller frees; docs/RENDERING.md → "Art styles").
        getArtStyle: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// The person's edit trail in this copy after `since`, as JSON
        /// (caller frees; docs/HISTORY.md → "The edit trail").
        editTrail: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: EditTrailRequest) Error![]u8,
        /// Apply a named art style to the whole project as ONE `edit:`
        /// checkpoint; answers what changed as JSON (caller frees).
        setArtStyle: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: SetArtStyleRequest) Error![]u8,
        /// The saved camera views (`editor.cameras`) as a JSON array, slot order.
        listCameraBookmarks: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// Save or update one view (`{"slot":2,"position":[…],"look_at":[…]}`).
        setCameraBookmark: *const fn (ctx: *anyopaque, json: []const u8) Error!void,
        /// Remove the view a slot number or a name picks.
        deleteCameraBookmark: *const fn (ctx: *anyopaque, key: []const u8) Error!void,
        /// Every tag of the open scene and every saved one, with its colour
        /// (`editor.tag_colors`), by tag (caller frees).
        listTagColors: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]TagColor,
        /// Save or clear one tag's colour.
        setTagColor: *const fn (ctx: *anyopaque, request: TagColorRequest) Error!void,
        /// Write it into `project.json` and into the live session.
        setTheme: *const fn (ctx: *anyopaque, request: SetThemeRequest) Error!void,
        /// Every line of `strings.json`, or of another language's table (caller frees).
        getStrings: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, language: []const u8) Error![]StringEntry,
        /// Write or delete one line of it.
        setString: *const fn (ctx: *anyopaque, request: SetStringRequest) Error!void,
        /// Throw a slot away.
        deleteSave: *const fn (ctx: *anyopaque, slot: []const u8) Error!void,
        /// The game's levels with the player's progress in each, the level
        /// being played and the options the player chose, as one JSON
        /// document (caller frees; docs/PROJECT_FORMAT.md -> "Levels and
        /// progression").
        getProgress: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// Forget every level completed and every option chosen.
        resetProgress: *const fn (ctx: *anyopaque) Error!void,
        /// Start a level now: a name, a number from 1, `next`, `current`, or
        /// empty to continue.
        startLevel: *const fn (ctx: *anyopaque, level: []const u8) Error!void,
        /// Copy a file into `assets/` and, when asked, make the entity that
        /// shows it (docs/ASSETS.md).
        importAsset: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: ImportAssetRequest) Error!ImportResult,
        /// Every file under `assets/` with its kind, size and user count.
        listAssets: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]AssetSummary,
        /// Delete a file from `assets/` (refused while something uses it).
        removeAsset: *const fn (ctx: *anyopaque, request: RemoveAssetRequest) Error!void,
        /// One file nothing uses, out of the project (`remove_file_ops.zig`).
        removeFile: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: RemoveFileRequest) Error!RemovedFile = removeFileUnsupported,
        setPlayState: *const fn (ctx: *anyopaque, state: PlayState) Error!void,
        getPlayState: *const fn (ctx: *anyopaque) PlayState,
        step: *const fn (ctx: *anyopaque, frames: u32) Error!void,
        /// Slow motion, fast-forward and pause-on-error (docs/TESTING.md →
        /// "Time controls").
        setTimeControls: *const fn (ctx: *anyopaque, request: TimeControlsRequest) Error!void,
        /// Play with the game camera at a given view; Stop puts it back.
        playFromHere: *const fn (ctx: *anyopaque, request: PlayFromHereRequest) Error!void,
        /// Stop, load the open scene as the last checkpoint committed it (no
        /// write to disk or git), Play.
        restartFromCheckpoint: *const fn (ctx: *anyopaque) Error!void,
        logs: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, max: u32) Error![]LogLine,
        check: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!CheckResult,
        checkpoint: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: CheckpointRequest) Error!CheckpointResult,
        /// What the person tuned while the scene was playing (caller frees).
        listPlayChanges: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!PlayChangeList,
        /// Re-apply that list to the stopped scene as ONE `edit:` checkpoint.
        keepPlayChanges: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!KeptPlayChanges,
        /// Forget the list; answers how many changes were dropped.
        discardPlayChanges: *const fn (ctx: *anyopaque) Error!u32,
        /// Write the project's "Publish from GitHub" workflow; one `edit:` checkpoint.
        writePublishWorkflow: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: PublishWorkflowRequest) Error!PublishWorkflowResult,
        /// Regenerate the project's agent files (the guide, `.mcp.json`, the references).
        writeAgentFiles: *const fn (ctx: *anyopaque) Error!AgentFilesResult,
        /// Build the project's native code and load it.
        buildNative: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: NativeBuildRequest) Error!NativeBuildResult,
        // ─── Blender (docs/ASSETS.md → "The art pipeline") ──────────
        /// What this machine has: Blender, its version, the add-on, `art/`.
        blenderStatus: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: BlenderStatusRequest) Error!BlenderStatus,
        /// Install the pinned Blender for this user and enable the add-on (the person's).
        setupBlender: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: BlenderSetupRequest) Error!BlenderSetupResult,
        /// A Python script or a shipped stage against a `.blend` under `art/`.
        blenderRun: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: BlenderRunRequest) Error!BlenderRunResult,
        /// Named views of a `.blend` to PNGs under `.zigame/blender/`.
        blenderRender: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: BlenderRenderRequest) Error!BlenderRenderResult,
        /// A `.blend` exported to glTF under `assets/`.
        blenderExport: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: BlenderExportRequest) Error!BlenderExportResult,
        /// The shipped stages, or one stage's parameters (needs no Blender).
        blenderStages: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: BlenderStagesRequest) Error!BlenderStagesResult,
        /// One stage check (mesh, rig, animation) answering numbers.
        artCheck: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, kind: ArtCheckKind, request: ArtCheckRequest) Error!ArtCheckResult,
        /// JSON Schema (draft 2020-12) for one registered component, or for the whole
        /// scene file when `component` is null.
        schema: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, component: ?[]const u8) Error![]const u8,
        /// `how_to`: how to do something with this engine and this project, as
        /// text (`ops/how_to_ops.zig`).
        howTo: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: HowToRequest) Error![]const u8,
        // ─── The harness (docs/TESTING.md) ───────────────────────────────
        injectInput: *const fn (ctx: *anyopaque, request: InjectInputRequest) Error!void,
        /// Shake a controller; recorded in the trace whether or not one is there.
        rumble: *const fn (ctx: *anyopaque, request: RumbleRequest) Error!RumbleResult,
        /// Which controller drives which player at this machine.
        controllers: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: ControllersRequest) Error!ControllersResult,
        /// A player's own controls and options, after changing one.
        playerSettings: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: PlayerSettingsRequest) Error!PlayerSettings,
        /// The words of the project's sounds, after changing some.
        subtitles: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: SubtitlesRequest) Error!Subtitles,
        /// Which colours of a picture look alike to somebody.
        checkColorblind: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: ColorblindRequest) Error!ColorblindReport,
        getState: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: StateRequest) Error!StateResult,
        events: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, filter: EventFilter) Error![]EventRecord,
        probePixels: *const fn (ctx: *anyopaque, request: ProbeRequest) Error!ProbeResult,
        runTests: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: TestRunRequest) Error!TestRunResult,
        bench: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: BenchRequest) Error!BenchResult,
        snapshot: *const fn (ctx: *anyopaque, request: SnapshotRequest) Error!void,
        loadSnapshot: *const fn (ctx: *anyopaque, name: []const u8) Error!void,
        /// Re-run a `.replay` in a SECOND session; the live world is untouched.
        replay: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: ReplayRequest) Error!ReplayResult,
        /// The files in `snapshots/`, headers only (caller frees).
        listSnapshots: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]SnapshotSummary,
        /// The files in `replays/`, headers only (caller frees).
        listReplays: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]ReplaySummary,
        /// The live per-system timings, WITHOUT measuring anything.
        getTimings: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!BenchResult,
        /// A moveset's frame data, from the file and measured (docs/FIGHTING.md).
        fighterFrames: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: FighterFramesRequest) Error!FighterFramesResult,
        bakeVat: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: BakeVatRequest) Error!BakeVatResult,
        /// One model file under `assets/` drawn by the engine's own renderer
        /// from named views, with its numbers. Defaulted like `eval`.
        renderAsset: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: RenderAssetRequest) Error!RenderAssetResult = api_asset_render.renderAssetUnsupported,
        /// The perf overlay's numbers and the budget warnings, measuring nothing.
        getPerf: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!PerfResult,
        /// Why it is slow: what a frame spends, on what and on whom
        /// (docs/TESTING.md → "Why is it slow?").
        perfReport: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: PerfReportRequest) Error!PerfReport = api_frame_report.perfReportUnsupported,
        /// What holds the memory, by kind and by file, and what grew
        /// (docs/TESTING.md → "What holds the memory?").
        memoryReport: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: MemoryReportRequest) Error!MemoryReport = api_memory_report.memoryReportUnsupported,
        netSimulate: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: NetSimulateRequest) Error!NetSimulateResult,
        netStatus: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!NetStatus,
        /// How the players' last blows came out, in words. Defaulted: a host
        /// with no project.
        judgedShots: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: JudgedShotsRequest) Error![]u8 = api_systems.judgedShotsUnsupported,
        /// Who is told of what, in words. Defaulted: a host with no project.
        whoIsTold: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: WhoIsToldRequest) Error![]u8 = api_systems.whoIsToldUnsupported,
        /// The person's yes to the network request the game made in the agent's
        /// run (`allow_game_network`). Defaulted: a host with no game has none.
        allowGameNetwork: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: []const u8) Error!GameNetworkAnswer = api_systems.allowGameNetworkUnsupported,
        /// The model and reasoning effort the project's agent CLI starts with
        /// (`set_agent_model`). Defaulted: a host with no project has no agent.
        setAgentModel: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: AgentModelRequest) Error!AgentModelChoice = api_agent_model.setAgentModelUnsupported,
        /// The saved frame budget (`perf`) as JSON, defaults filled in (caller frees).
        getPerfSettings: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// Validate and save a `perf` patch; the live monitor takes it at once.
        setPerfSettings: *const fn (ctx: *anyopaque, json: []const u8) Error!void,
        /// The saved `net` settings (the lockstep tick rate) as JSON, defaults filled in (caller frees).
        getNetSettings: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// Validate and save a `net` patch; refused while a match is live.
        setNetSettings: *const fn (ctx: *anyopaque, json: []const u8) Error!void,
        /// Whether code signing is set up on THIS machine (the person's own
        /// `signing.json`, never the project's), as JSON (caller frees).
        getSigning: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// Merge a patch into the person's `signing.json`. The `set_signing`
        /// tool asks the person for every write (amended 2026-09-27).
        setSigning: *const fn (ctx: *anyopaque, json: []const u8) Error!void,
        /// Sign a scratch program with the person's setup and verify it
        /// (`package/signing_check.zig`), as JSON (caller frees).
        testSigning: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// The editor's version check (`package/engine_release.zig`): the
        /// setting and what the last check found, as JSON; fetches only when
        /// the person turned the daily check on and it is due (caller frees).
        checkEngineUpdate: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// zigame updating itself (`package/update_engine.zig`): download the
        /// newest release for this install and restart into it, as JSON
        /// (caller frees). Only after the person's yes on the card.
        applyEngineUpdate: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// Go back to the version the last update replaced, restarting into
        /// it, as JSON (caller frees). Only after the person's yes on the card.
        rollbackEngineUpdate: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// Which releases the version check and zigame's own update read
        /// (`stable` or `pre-release`), as JSON (caller frees). Only after the
        /// person's yes on the card.
        setUpdateChannel: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, channel: []const u8) Error![]u8,
        /// The zigame versions kept on this machine, the one the project
        /// names and a download under way, as JSON (caller frees).
        listEngines: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// Download a zigame version into the person's store, off the frame,
        /// as JSON (caller frees). Only after the person's yes on the card.
        fetchEngine: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, version: []const u8) Error![]u8,
        /// Copy the version the project names into the project, as JSON
        /// (caller frees). Fetches nothing.
        keepEngine: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// Try an upgrade on a copy, or report, take or leave it, as JSON
        /// (caller frees).
        upgradeProject: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: UpgradeRequest) Error![]u8,
        /// List what zigame does otherwise than an older one, and which of it
        /// the project has, or turn one, as JSON (caller frees).
        behaviour: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: BehaviourRequest) Error![]u8,
        /// Keep a saved game as a sample, or load the samples and say what is
        /// lost, as JSON (caller frees).
        sampleSaves: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: SampleSavesRequest) Error![]u8,
        // ─── Scene tree ──────────────────────────────────────────────────
        reparent: *const fn (ctx: *anyopaque, request: ReparentRequest) Error!void,
        /// Copy each entity with its subtree; returns the new roots (caller frees).
        duplicate: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, entities: []const Entity) Error![]Entity,
        // ─── Prefabs ────────────────────────────
        /// Every file under `prefabs/` with its where-used counts (caller frees).
        listPrefabs: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]PrefabSummary,
        /// Save a subtree as a prefab file; the subtree becomes its instance.
        makePrefab: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: MakePrefabRequest) Error!MadePrefab,
        /// Write a humanoid ragdoll into the open scene; answers its root.
        makeRagdoll: *const fn (ctx: *anyopaque, request: MakeRagdollRequest) Error!Entity,
        /// Shatter a `Breakable` now; answers how many pieces it made.
        breakNow: *const fn (ctx: *anyopaque, entity: Entity) Error!u32,
        /// An active ragdoll's dials and pose, on its root.
        ragdollPose: *const fn (ctx: *anyopaque, request: RagdollPoseRequest) Error!void,
        // ─── Crowds (docs/SCALE.md) ─────────────────────────────────────
        /// Every crowd's units, ticks and per-phase cost (caller frees).
        crowdStats: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!CrowdStats,
        clothStats: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!ClothStats,
        /// A character's animation state machine: states, parameters, the last transitions (caller frees).
        animationStates: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: AnimationStatesRequest) Error!AnimationStatesReport,
        /// An animation state machine drawn as a graph into a PNG (caller frees the result's strings).
        animationGraph: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: AnimationGraphRequest) Error!AnimationGraphResult,
        /// Every `LimbIk` limb and what the last tick measured (caller frees).
        limbStats: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!LimbStats,
        /// The model's skin and coat in the rest pose.
        checkCreature: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: CreatureRequest) Error!CreatureResult = creature.unsupported,
        /// The walkable ground and how its agents do; the way between two places (each `deinit`s).
        navReport: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: NavReportRequest) Error!NavReport = api_nav.navReportUnsupported,
        navRoute: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: NavRouteRequest) Error!NavRoute = api_nav.navRouteUnsupported,
        /// A physics body fitted to a skinned model and saved beside it (free with `deinit`).
        makeBody: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: MakeBodyRequest) Error!BodyReport = api_skeleton_body.makeBodyUnsupported,
        /// The body saved beside a model, as the simulation reads it (free with `deinit`).
        getBody: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: GetBodyRequest) Error!BodyReport = api_skeleton_body.getBodyUnsupported,
        /// Every character that can fall, and how each one lies (free with `deinit`).
        ragdollStats: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!RagdollStats = api_ragdolls.ragdollStatsUnsupported,
        /// A character's bones turned by hand, and how each one stands (free with `deinit`).
        poseBones: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: PoseBonesRequest) Error!PoseBonesReport = api_posed_bones.poseBonesUnsupported,
        /// The shapes of a character's model and those it wears (free with `deinit`).
        blendShapes: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: BlendShapesRequest) Error!BlendShapesReport = api_worn_shapes.blendShapesUnsupported,
        /// The clips of one model made another's to play (free with `deinit`).
        borrowClips: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: BorrowClipsRequest) Error!BorrowClipsReport = api_borrowed_clips.borrowClipsUnsupported,
        /// Units into a crowd; live state, never a checkpoint.
        crowdSpawn: *const fn (ctx: *anyopaque, request: CrowdSpawnRequest) Error!CrowdSpawnResult,
        /// Hurt or kill the units in a radius; the deaths are trace rows.
        crowdDamage: *const fn (ctx: *anyopaque, request: CrowdDamageRequest) Error!CrowdDamageResult,
        /// The units in a radius (caller frees).
        crowdQuery: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: CrowdQueryRequest) Error!CrowdQueryResult,
        /// A new instance of a prefab; answers its root.
        instantiate: *const fn (ctx: *anyopaque, request: InstantiateRequest) Error!Entity,
        /// Write an instance into its prefab; every other instance follows.
        applyPrefab: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: ApplyPrefabRequest) Error!AppliedPrefab,
        /// Put an instance (or part of it) back to its prefab.
        revertOverrides: *const fn (ctx: *anyopaque, request: RevertOverridesRequest) Error!void,
        /// Move, rotate or scale entities; `Transform` only, no checkpoint.
        transform: *const fn (ctx: *anyopaque, request: TransformRequest) Error!void,
        /// Replace the session's selection.
        select: *const fn (ctx: *anyopaque, request: SelectRequest) Error!void,
        /// Read it back, with the names (caller frees).
        getSelection: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!SelectionResult,
        /// Which debug-draw layers the session draws.
        getDebugDraw: *const fn (ctx: *anyopaque) Error!DebugDraw,
        /// Switch debug-draw layers on and off; answers what is on afterwards.
        setDebugDraw: *const fn (ctx: *anyopaque, request: DebugDrawRequest) Error!DebugDraw,
        /// The view of what a picture costs that the editor shows; answers it.
        debugView: *const fn (ctx: *anyopaque, change: ?DebugView) Error!DebugView,
        // ─── Checkpoint history (docs/HISTORY.md) ────────────────────────
        history: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, options: HistoryOptions) HistoryError!HistoryLog,
        startHistory: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) HistoryError!CheckpointResult,
        planRollback: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8) HistoryError!RollbackPlan,
        rollback: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: RollbackRequest) HistoryError!RollbackResult,
        returnToLatest: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, choices: RollbackChoices) HistoryError!RollbackResult,
        saveVersion: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: SaveVersionRequest) HistoryError![]u8,
        listVersions: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) HistoryError!VersionList,
        deleteVersion: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8) HistoryError!void,
        fork: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: ForkRequest) HistoryError![]u8,
        listForks: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) HistoryError!ForkList,
        planSwitch: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, fork: []const u8) HistoryError!RollbackPlan,
        switchTo: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: SwitchRequest) HistoryError!SwitchResult,
        makeMainLine: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, fork: []const u8) HistoryError!MakeMainLineResult,
        keepBoth: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, fork: []const u8) HistoryError!KeepBothResult,
        compare: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: CompareRequest) HistoryError!Comparison,
        listAside: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) HistoryError!AsideList,
        restoreAside: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8) HistoryError!RestoreResult,
        deleteAside: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, id: []const u8) HistoryError!DeletedAside,
        /// One line of Lua (docs/SCRIPTING.md → "The console"). Defaulted, so an
        /// implementation with no Lua answers `NotSupported` without a stub.
        eval: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: EvalRequest) Error!EvalResult = evalUnsupported,
        /// A chunk of Lua with the scripts' API (the agent's writing door,
        /// D24 as amended). Defaulted like `eval`.
        runLua: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: RunLuaRequest) Error!RunLuaResult = runLuaUnsupported,
        // ─── Publishing ────────────────────────────────────────────
        // Defaulted like `eval`: an implementation with no project files
        // answers `NotSupported` without a stub of its own.
        /// `project.json` → `publish`, defaults filled in (JSON; caller frees).
        getPublishSettings: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error![]u8 = publishSettingsUnsupported,
        /// Validate and save a partial `publish` patch; null resets a field.
        setPublishSettings: *const fn (ctx: *anyopaque, json: []const u8) Error!void = setPublishSettingsUnsupported,
        /// What a publish would do, and what would refuse it.
        planPublish: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: PublishRequest) PublishError!PublishPlan = planPublishUnsupported,
        /// Build a release: bump, changelog, one checkpoint, every target, tag.
        publish: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: PublishRequest) PublishError!PublishReport = publishUnsupported,
        /// Push a built release to itch.io with the person's butler. The
        /// person's only: never an MCP tool, never proxied (`mailbox.zig`).
        uploadRelease: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: UploadRequest) PublishError!UploadReport = uploadUnsupported,
        /// Connect itch.io: install butler when missing, then log it in. The
        /// person's only, like the upload: never an MCP tool, never proxied.
        connectItch: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: ConnectRequest) PublishError!ConnectReport = connectUnsupported,
        // ─── Packages ──────────────────────────────────────────────
        /// Every package and whether its files match what `project.json` pins.
        listPackages: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!PackageList = listPackagesUnsupported,
        /// Fetch a package into `packages/<name>/` and pin it (one checkpoint).
        addPackage: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: AddPackageRequest) PackageError!PackageChange = addPackageUnsupported,
        /// A newer revision of an added package (one checkpoint).
        updatePackage: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: UpdatePackageRequest) PackageError!PackageChange = updatePackageUnsupported,
        /// Delete a package and its entry (one checkpoint).
        removePackage: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: RemovePackageRequest) PackageError!PackageChange = removePackageUnsupported,
        // ─── Project tools ─────────────────────────────────────────
        /// Every `register_tool` in `tools/*.lua`, and what refused to load.
        listProjectTools: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!ProjectToolList = listProjectToolsUnsupported,
        /// Run one project tool's handler with its arguments.
        callProjectTool: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: CallProjectToolRequest) Error!ProjectToolResult = callProjectToolUnsupported,
        /// Procedural worlds (docs/PROCGEN.md): what a `Planet` or
        /// `TerrainVolume` has streamed, a region generated again, one edit.
        /// A backend with no worlds (the stub) answers `NotSupported`.
        planetStats: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: PlanetStatsRequest) Error![]PlanetStats = planetStatsUnsupported,
        regenerateRegion: *const fn (ctx: *anyopaque, request: RegenerateRegionRequest) Error!RegenerateResult = regenerateRegionUnsupported,
        editPlanet: *const fn (ctx: *anyopaque, request: EditPlanetRequest) Error!EditPlanetResult = editPlanetUnsupported,
        // ─── What the person always allows — never proxied, never a tool ─
        /// Every tool the person always allows in the open project.
        listPermissions: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!PermissionList = listPermissionsUnsupported,
        /// Forget them all ("Ask again for everything"). How many there were.
        resetPermissions: *const fn (ctx: *anyopaque) Error!u32 = resetPermissionsUnsupported,
        /// Add a tool to one list, for the open project or every project.
        addPermission: *const fn (ctx: *anyopaque, rule: PermissionRule) Error!PermissionAdded = addPermissionUnsupported,
        /// Take a tool off one list, for the open project or every project:
        /// its next prompt asks again. Whether it was there.
        removePermission: *const fn (ctx: *anyopaque, rule: PermissionRule) Error!bool = removePermissionUnsupported,
        /// The skip-every-prompt switch for the open project.
        setPermissionBypass: *const fn (ctx: *anyopaque, on: bool) Error!BypassAnswer = setPermissionBypassUnsupported,
        // ─── A kit in one call (docs/ASSETS.md → "Importing a kit") ─────
        /// Many files, a folder or a ZIP into `assets/`, one checkpoint.
        importAssets: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: ImportAssetsRequest) Error!ImportAssetsResult = importAssetsUnsupported,
        /// Download a URL and import it the same way (the person is asked).
        fetchAsset: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: FetchAssetRequest) Error!ImportAssetsResult = fetchAssetUnsupported,
        /// Record (or forget) where a file or folder came from (`credits.json`).
        creditAsset: *const fn (ctx: *anyopaque, request: CreditAssetRequest) Error!void = creditAssetUnsupported,
        // ─── Tripo on the person's own account (docs/ASSETS.md → "Tripo") ─
        /// The free checks of a preset's pictures and what generating would send and cost.
        tripoCheck: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: TripoPicturesRequest) Error!TripoPlanResult = tripoPicturesUnsupported,
        /// Send them to Tripo on the person's key (the person is asked; credits are spent).
        tripoGenerate: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: TripoGenerateRequest) Error!TripoPlanResult = tripoGenerateUnsupported,
        /// A job's task state now (one call; writes nothing).
        tripoPoll: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: TripoJobRequest) Error!TripoJobResult = tripoJobUnsupported,
        /// A finished job's model and picture into its folder, `job.json` brought up to date.
        tripoDownload: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: TripoJobRequest) Error!TripoJobResult = tripoJobUnsupported,
        /// A downloaded job's model into `assets/` through `import_assets`, credited.
        /// A downloaded job's model made into a clean GLB in Blender (free, local).
        tripoClean: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: TripoCleanRequest) Error!TripoJobResult = tripoCleanUnsupported,
        tripoImport: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: TripoImportRequest) Error!TripoJobResult = tripoImportUnsupported,
        /// Every job, the budget, the presets and whether a key is set.
        tripoJobs: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!TripoJobsResult = tripoJobsUnsupported,
        // ─── Sounds and music made for the game (docs/AUDIO.md) ─────────
        /// A sound effect from a preset and parameters: WAV + recipe + credit.
        makeSound: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: MakeSoundRequest) Error!MadeAudio = makeSoundUnsupported,
        /// A looping track from a mood, a key, a tempo and a seed.
        makeMusic: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: MakeMusicRequest) Error!MadeAudio = makeMusicUnsupported,
        // ─── The authoring doors run 6 lacked (docs/GAME_QUALITY.md) ────
        /// Turn an entity to look at a point or another entity (`aim_ops.zig`).
        aim: *const fn (ctx: *anyopaque, request: AimRequest) Error!Aimed = aimUnsupported,
        /// A table of entities and prefab instances into a scene, one checkpoint (`place_ops.zig`).
        place: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: PlaceRequest) Error!Placed = placeUnsupported,
        copies: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: CopiesRequest) Error!Copies = copiesUnsupported,
        /// A list of moments played and looked at in one call (`play_look_ops.zig`).
        playLook: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: PlayLookRequest) Error!PlayLookResult = playLookUnsupported,
        // ─── Many entities in one call (`entity_batch_ops.zig`) ─────────
        /// Many entities with their components' fields (`get_entities`).
        getEntities: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: GetEntitiesRequest) Error!EntitiesRead = getEntitiesUnsupported,
        /// A list of edits, all or nothing (`edit_entities`).
        editEntities: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: EditEntitiesRequest) Error!EditedEntities = editEntitiesUnsupported,
        /// A small PNG for a particle or a decal, credited as made (`texture_ops.zig`).
        makeTexture: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: MakeTextureRequest) Error!MadeTexture = makeTextureUnsupported,
        /// One time line in words, or every story file (`timeline_ops.zig`).
        getTimeline: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: GetTimelineRequest) Error!TimelineAnswer = timelineUnsupported(GetTimelineRequest),
        /// Change a time line's file, or write one from shots in words.
        setTimeline: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: SetTimelineRequest) Error!TimelineAnswer = timelineUnsupported(SetTimelineRequest),
        /// Play one in a session of its own and take pictures (`timeline_strip_ops.zig`).
        timelineStrip: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: TimelineStripRequest) Error!TimelineAnswer = timelineUnsupported(TimelineStripRequest),
        /// Play, hold and move one in the running game.
        playTimeline: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: PlayTimelineRequest) Error!TimelineAnswer = timelineUnsupported(PlayTimelineRequest),
        // ─── Effect files (`effect_file_ops.zig`) ─────────────────────────
        effects: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: EffectsRequest) Error!EffectsReport = effectsUnsupported,
        makeEffect: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: MakeEffectRequest) Error!MadeEffect = makeEffectUnsupported,
        effectStrip: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: EffectStripRequest) Error!EffectStrip = effectStripUnsupported,
        bakeEffect: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: BakeEffectRequest) Error!BakedEffect = bakeEffectUnsupported,
        // ─── Lanes (`lane_ops.zig`) ─────────────────
        /// A copy of the project at `.claude/worktrees/<name>`, and its worker.
        laneNew: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: LaneNewRequest) Error!LaneAnswer = laneNewUnsupported,
        /// Every lane, its worker and its record.
        laneLs: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) Error!LaneList = laneLsUnsupported,
        /// Stop a lane's worker; its folder stays.
        laneStop: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8) Error!LaneAnswer = laneStopUnsupported,
        /// Take a lane's folder away (the person's alone: `forbidden_tool_names`).
        laneRm: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: LaneRmRequest) Error!LaneAnswer = laneRmUnsupported,
        /// Merge a lane back as one `merge: ` commit, or answer its conflicts
        /// (`merge_lane_ops.zig`, docs/HISTORY.md -> "Merging").
        mergeLane: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: MergeLaneRequest) Error!MergeLaneAnswer = mergeLaneUnsupported,
        /// Read or change the person's kept-copies settings (theirs alone:
        /// `forbidden_tool_names`).
        laneKeep: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: LaneKeepRequest) Error!LaneKeepAnswer = laneKeepUnsupported,
    };

    pub fn listEntities(self: Ops, allocator: std.mem.Allocator) Error![]EntitySummary {
        return self.vtable.listEntities(self.ctx, allocator);
    }
    pub fn getEntity(self: Ops, allocator: std.mem.Allocator, entity: Entity) Error!EntityDetail {
        return self.vtable.getEntity(self.ctx, allocator, entity);
    }
    pub fn spawn(self: Ops, request: SpawnRequest) Error!Entity {
        return self.vtable.spawn(self.ctx, request);
    }
    pub fn setComponent(self: Ops, request: SetComponentRequest) Error!void {
        return self.vtable.setComponent(self.ctx, request);
    }
    pub fn removeComponent(self: Ops, entity: Entity, component: []const u8) Error!void {
        return self.vtable.removeComponent(self.ctx, entity, component);
    }
    /// Rename an entity. The name is what `list_entities`, the outliner and the
    /// scene file show; it is cut to `World.Name.max_len` bytes.
    pub fn rename(self: Ops, entity: Entity, name: []const u8) Error!void {
        return self.vtable.rename(self.ctx, entity, name);
    }
    pub fn destroy(self: Ops, entity: Entity) Error!void {
        return self.vtable.destroy(self.ctx, entity);
    }
    pub fn loadScene(self: Ops, path: []const u8) Error!void {
        return self.vtable.loadScene(self.ctx, path);
    }
    /// Write the live world to `path` (project-relative) and adopt it as the
    /// open scene.
    ///
    /// ⚠ **The implementation may take ownership of the name.** Do not pass a
    /// slice you read off the session (`Session.scene_path`) — pass your own
    /// copy, and do not use `path` after the call returns. `Ctrl+S` in the
    /// editor did exactly that and read freed memory (gate run 2026-09-04).
    pub fn saveScene(self: Ops, path: []const u8) Error!void {
        return self.vtable.saveScene(self.ctx, path);
    }
    /// **The open world as its scene file would hold it, written nowhere** —
    /// what `zigame://scene` reads. Not `saveScene` to a cache file: a save
    /// REMEMBERS its path, so reading the resource used to point every later
    /// checkpoint at `.zigame/scene.json`.
    pub fn sceneJson(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.sceneJson(self.ctx, allocator);
    }
    /// `load_scene` with a mode: `.additive` adds a scene under the
    /// loaded ones and `.unload` takes one out, both without stopping play.
    pub fn loadSceneWith(self: Ops, request: LoadSceneRequest) Error!void {
        return self.vtable.loadSceneWith(self.ctx, request);
    }
    /// Every scene file under `scenes/` (and any other loaded one), with what
    /// is loaded right now.
    pub fn listScenes(self: Ops, allocator: std.mem.Allocator) Error![]SceneInfo {
        return self.vtable.listScenes(self.ctx, allocator);
    }
    /// Write an empty scene file at `path` (`scenes/level3.json`).
    pub fn createScene(self: Ops, path: []const u8) Error!void {
        return self.vtable.createScene(self.ctx, path);
    }
    /// Copy a scene file to a new path.
    pub fn duplicateScene(self: Ops, request: DuplicateSceneRequest) Error!void {
        return self.vtable.duplicateScene(self.ctx, request);
    }
    /// Move a scene file and rewrite every reference to it.
    pub fn renameScene(self: Ops, allocator: std.mem.Allocator, request: RenameSceneRequest) Error!RenameSceneResult {
        return self.vtable.renameScene(self.ctx, allocator, request);
    }
    /// Delete a scene file; refused while it is loaded, is the start scene,
    /// or (without `force`) is named by another file. The person's action.
    pub fn deleteScene(self: Ops, request: DeleteSceneRequest) Error!void {
        return self.vtable.deleteScene(self.ctx, request);
    }
    /// Make `path` the scene the game opens with.
    pub fn setStartScene(self: Ops, path: []const u8) Error!void {
        return self.vtable.setStartScene(self.ctx, path);
    }
    /// Make a loaded scene the one new root entities go to.
    pub fn setActiveScene(self: Ops, path: []const u8) Error!void {
        return self.vtable.setActiveScene(self.ctx, path);
    }
    pub fn screenshot(self: Ops, request: ScreenshotRequest) Error!void {
        return self.vtable.screenshot(self.ctx, request);
    }

    /// One frame at any size, or a replay as an image sequence
    /// (docs/RENDERING.md → "Capture"). Free the result with
    /// `Session.freeCaptureResult`.
    pub fn capture(self: Ops, allocator: std.mem.Allocator, request: CaptureRequest) Error!CaptureResult {
        return self.vtable.capture(self.ctx, allocator, request);
    }
    pub fn playSound(self: Ops, request: PlaySoundRequest) Error!void {
        return self.vtable.playSound(self.ctx, request);
    }
    /// Play a cue in the running game; answers in words what was started and
    /// what of it could not be shown (caller frees). `NotSupported` while
    /// nothing plays, `NotFound` for a name nothing answers to.
    pub fn playCue(self: Ops, allocator: std.mem.Allocator, request: PlayCueRequest) Error![]u8 {
        return self.vtable.playCue(self.ctx, allocator, request);
    }
    /// Set (or add to) one game variable. `NotFound` when the scene has no
    /// `Variables` component, or no variable by that name and no `declare`.
    /// Make a `Spawner` produce one copy right now. Answers the new entity.
    pub fn spawnNow(self: Ops, entity: Entity) Error!Entity {
        return self.vtable.spawnNow(self.ctx, entity);
    }
    /// Make a `Spawner`'s burst now as ordinary entities the scene saves, where
    /// the editor drew them; its burst goes to 0. Stopped only (else `refused`).
    pub fn unpackSpawner(self: Ops, entity: Entity) Error!UnpackedSpawner {
        return self.vtable.unpackSpawner(self.ctx, entity);
    }

    /// Every named action with what is bound to it and what it reads now.
    pub fn getInputMap(self: Ops, allocator: std.mem.Allocator) Error![]InputAction {
        return self.vtable.getInputMap(self.ctx, allocator);
    }

    /// Every context the input map names (docs/PROJECT_FORMAT.md ->
    /// "Contexts"), and which are on for player 1 now.
    pub fn getInputContexts(self: Ops, allocator: std.mem.Allocator) Error![]InputContextInfo {
        return self.vtable.getInputContexts(self.ctx, allocator);
    }

    /// Rebind one action: `project.json` is rewritten and the live session
    /// picks it up at once.
    pub fn setInputMap(self: Ops, request: SetInputMapRequest) Error!void {
        return self.vtable.setInputMap(self.ctx, request);
    }

    /// Write the game's state to a slot (`saves/<slot>.json`).
    pub fn saveGame(self: Ops, request: SaveGameRequest) Error!void {
        return self.vtable.saveGame(self.ctx, request);
    }

    /// Read a slot back into the live world. `NotFound` when there is no
    /// such slot.
    pub fn loadGame(self: Ops, slot: []const u8) Error!void {
        return self.vtable.loadGame(self.ctx, slot);
    }

    /// Every slot in `saves/`, newest first.
    pub fn listSaves(self: Ops, allocator: std.mem.Allocator) Error![]SaveSummary {
        return self.vtable.listSaves(self.ctx, allocator);
    }

    /// Delete a slot.
    pub fn deleteSave(self: Ops, slot: []const u8) Error!void {
        return self.vtable.deleteSave(self.ctx, slot);
    }

    /// The levels, the player's progress in each and their options (JSON).
    pub fn getProgress(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.getProgress(self.ctx, allocator);
    }

    /// Forget the player's progress and options.
    pub fn resetProgress(self: Ops) Error!void {
        return self.vtable.resetProgress(self.ctx);
    }

    /// Start a level now.
    pub fn startLevel(self: Ops, level: []const u8) Error!void {
        return self.vtable.startLevel(self.ctx, level);
    }

    /// Set one mix bus's volume.
    pub fn setBusVolume(self: Ops, request: SetBusVolumeRequest) Error!void {
        return self.vtable.setBusVolume(self.ctx, request);
    }

    /// Every mix bus with its volume.
    pub fn getBuses(self: Ops, allocator: std.mem.Allocator) Error![]BusVolume {
        return self.vtable.getBuses(self.ctx, allocator);
    }

    /// Show one of the scene's screens (docs/UI.md → "Screens").
    pub fn showScreen(self: Ops, request: ShowScreenRequest) Error!void {
        return self.vtable.showScreen(self.ctx, request);
    }
    /// Take one down; an empty name takes the front one.
    pub fn hideScreen(self: Ops, request: HideScreenRequest) Error!void {
        return self.vtable.hideScreen(self.ctx, request);
    }
    pub fn getScreens(self: Ops, allocator: std.mem.Allocator) Error![]ScreenInfo {
        return self.vtable.getScreens(self.ctx, allocator);
    }
    /// A screen measured for a window size: every widget's rectangle and what
    /// the layout rules say about them.
    pub fn screenLayout(self: Ops, allocator: std.mem.Allocator, request: ScreenLayoutRequest) Error!ScreenLayout {
        return self.vtable.screenLayout(self.ctx, allocator, request);
    }
    /// Every screen in every window and language: what is wrong with it, and what to
    /// write instead.
    pub fn screenCheck(self: Ops, allocator: std.mem.Allocator, request: ScreenCheckRequest) Error!ScreenCheck {
        return self.vtable.screenCheck(self.ctx, allocator, request);
    }
    pub fn getTheme(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.getTheme(self.ctx, allocator);
    }
    pub fn listFonts(self: Ops, allocator: std.mem.Allocator) Error![]FontEntry {
        return self.vtable.listFonts(self.ctx, allocator);
    }
    pub fn getWindowSettings(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.getWindowSettings(self.ctx, allocator);
    }
    pub fn getPhysicsSettings(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.getPhysicsSettings(self.ctx, allocator);
    }

    /// Read saved starting gains; the caller owns the returned JSON.
    pub fn getAudioSettings(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.getAudioSettings(self.ctx, allocator);
    }

    /// Patch saved bus gains/declarations and apply to a stopped preview.
    pub fn setAudioSettings(self: Ops, json: []const u8) Error!void {
        return self.vtable.setAudioSettings(self.ctx, json);
    }

    /// Read saved rendering defaults; the caller owns the returned JSON.
    pub fn getRenderingSettings(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.getRenderingSettings(self.ctx, allocator);
    }

    /// Save a partial rendering patch, available during play and pause too.
    pub fn setRenderingSettings(self: Ops, json: []const u8) Error!void {
        return self.vtable.setRenderingSettings(self.ctx, json);
    }
    pub fn getMetadataSettings(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.getMetadataSettings(self.ctx, allocator);
    }
    pub fn setMetadataSettings(self: Ops, json: []const u8) Error!void {
        return self.vtable.setMetadataSettings(self.ctx, json);
    }
    pub fn setWindowSettings(self: Ops, json: []const u8) Error!void {
        return self.vtable.setWindowSettings(self.ctx, json);
    }
    pub fn setPhysicsSettings(self: Ops, json: []const u8) Error!void {
        return self.vtable.setPhysicsSettings(self.ctx, json);
    }
    /// The snapping steps the editor's gizmo uses; the caller owns the JSON.
    pub fn getSnapSettings(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.getSnapSettings(self.ctx, allocator);
    }
    /// Save a partial `editor.snap` (grid, angle_degrees, scale_step).
    pub fn setSnapSettings(self: Ops, json: []const u8) Error!void {
        return self.vtable.setSnapSettings(self.ctx, json);
    }
    /// The scene's `Environment` (null when it has none), the directional
    /// light a preset turns and the preset names; the caller owns the JSON
    /// (docs/PROJECT_FORMAT.md → "Environment").
    pub fn getEnvironment(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.getEnvironment(self.ctx, allocator);
    }
    /// Apply `{"preset": "noon"|"sunset"|"night", "environment": {fields}}`
    /// to the scene's `Environment`, making it when missing. All-or-nothing.
    pub fn setEnvironment(self: Ops, json: []const u8) Error!void {
        return self.vtable.setEnvironment(self.ctx, json);
    }
    /// The art style the project wears (`project.json` → `art_style`) and
    /// every style the engine draws, with what each writes and its hints;
    /// the caller owns the JSON (docs/RENDERING.md → "Art styles").
    pub fn getArtStyle(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.getArtStyle(self.ctx, allocator);
    }
    /// **The person's edit trail** in this copy: what they changed — the
    /// entity, component, field, old and new value, or the file — when, and
    /// whether on disk; the caller owns the JSON (docs/HISTORY.md → "The edit
    /// trail").
    pub fn editTrail(self: Ops, allocator: std.mem.Allocator, request: EditTrailRequest) Error![]u8 {
        return self.vtable.editTrail(self.ctx, allocator, request);
    }
    /// Dress the whole project in one art style — every scene's surfaces,
    /// outlines, cameras and sprites, the material files they wear and
    /// `project.json` — as one `edit:` checkpoint Undo reverts. The caller
    /// owns the answer (what changed, as JSON).
    pub fn setArtStyle(self: Ops, allocator: std.mem.Allocator, request: SetArtStyleRequest) Error![]u8 {
        return self.vtable.setArtStyle(self.ctx, allocator, request);
    }
    /// The saved camera views as a JSON array; the caller owns it.
    pub fn listCameraBookmarks(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.listCameraBookmarks(self.ctx, allocator);
    }
    /// Save a new view or change an existing one (a partial object on a slot).
    pub fn setCameraBookmark(self: Ops, json: []const u8) Error!void {
        return self.vtable.setCameraBookmark(self.ctx, json);
    }
    /// Remove one saved view by slot (`"2"`) or name.
    pub fn deleteCameraBookmark(self: Ops, key: []const u8) Error!void {
        return self.vtable.deleteCameraBookmark(self.ctx, key);
    }
    /// Every tag the open scene uses or `project.json` colours, with the
    /// colour its chip is drawn in; free with `Session.freeTagColors`.
    pub fn listTagColors(self: Ops, allocator: std.mem.Allocator) Error![]TagColor {
        return self.vtable.listTagColors(self.ctx, allocator);
    }
    /// Pin one tag's colour in `editor.tag_colors` (null color: automatic).
    pub fn setTagColor(self: Ops, request: TagColorRequest) Error!void {
        return self.vtable.setTagColor(self.ctx, request);
    }
    pub fn setTheme(self: Ops, request: SetThemeRequest) Error!void {
        return self.vtable.setTheme(self.ctx, request);
    }
    pub fn getStrings(self: Ops, allocator: std.mem.Allocator, language: []const u8) Error![]StringEntry {
        return self.vtable.getStrings(self.ctx, allocator, language);
    }
    pub fn setString(self: Ops, request: SetStringRequest) Error!void {
        return self.vtable.setString(self.ctx, request);
    }

    pub fn setVariable(self: Ops, request: SetVariableRequest) Error!void {
        return self.vtable.setVariable(self.ctx, request);
    }
    /// The game's variables, in the order the scene declares them.
    pub fn getVariables(self: Ops, allocator: std.mem.Allocator) Error![]VariableValue {
        return self.vtable.getVariables(self.ctx, allocator);
    }
    /// Bring a file into the project and, when asked, make the entity that
    /// shows it. One call, one checkpoint (docs/ASSETS.md).
    pub fn importAsset(self: Ops, allocator: std.mem.Allocator, request: ImportAssetRequest) Error!ImportResult {
        return self.vtable.importAsset(self.ctx, allocator, request);
    }
    /// Everything under `assets/`, with how many scenes and materials use it.
    pub fn listAssets(self: Ops, allocator: std.mem.Allocator) Error![]AssetSummary {
        return self.vtable.listAssets(self.ctx, allocator);
    }
    /// Delete an asset. Refused with `error.InvalidField` while something
    /// still references it, unless `force`.
    pub fn removeAsset(self: Ops, request: RemoveAssetRequest) Error!void {
        return self.vtable.removeAsset(self.ctx, request);
    }
    /// Take one file nothing uses out of the project; refused with the names of
    /// its users (docs/PROJECT_FORMAT.md → "Removing a file"). Free with `deinit`.
    pub fn removeFile(self: Ops, allocator: std.mem.Allocator, request: RemoveFileRequest) Error!RemovedFile {
        return self.vtable.removeFile(self.ctx, allocator, request);
    }
    pub fn setPlayState(self: Ops, state: PlayState) Error!void {
        return self.vtable.setPlayState(self.ctx, state);
    }
    pub fn getPlayState(self: Ops) PlayState {
        return self.vtable.getPlayState(self.ctx);
    }
    pub fn step(self: Ops, frames: u32) Error!void {
        return self.vtable.step(self.ctx, frames);
    }
    /// Slow motion / fast-forward (the fixed step never changes) and
    /// pause-on-error. Allowed in every play state; the scale is the
    /// session's, survives Stop and is never saved.
    pub fn setTimeControls(self: Ops, request: TimeControlsRequest) Error!void {
        return self.vtable.setTimeControls(self.ctx, request);
    }
    /// **Play from here**: Stop if running, then Play with the active game
    /// camera placed at the requested view — a play-only override, so Stop
    /// restores the scene's camera. `NotSupported` when no view is given and
    /// the host reported none.
    pub fn playFromHere(self: Ops, request: PlayFromHereRequest) Error!void {
        return self.vtable.playFromHere(self.ctx, request);
    }
    /// **Restart from the last checkpoint**: Stop, load the open scene as the
    /// last commit has it (unsaved world edits are dropped; nothing is
    /// written), Play. `NotSupported` without a git history, `NotFound` when
    /// no scene is open or the commit does not have it.
    pub fn restartFromCheckpoint(self: Ops) Error!void {
        return self.vtable.restartFromCheckpoint(self.ctx);
    }
    pub fn logs(self: Ops, allocator: std.mem.Allocator, max: u32) Error![]LogLine {
        return self.vtable.logs(self.ctx, allocator, max);
    }
    pub fn check(self: Ops, allocator: std.mem.Allocator) Error!CheckResult {
        return self.vtable.check(self.ctx, allocator);
    }
    pub fn checkpoint(self: Ops, allocator: std.mem.Allocator, request: CheckpointRequest) Error!CheckpointResult {
        return self.vtable.checkpoint(self.ctx, allocator, request);
    }
    /// Everything a person tuned while the scene was playing — the list the
    /// editor's Keep card offers back after Stop. Read-only.
    pub fn listPlayChanges(self: Ops, allocator: std.mem.Allocator) Error!PlayChangeList {
        return self.vtable.listPlayChanges(self.ctx, allocator);
    }
    /// **Keep**: re-apply that list, in order, to the stopped scene and record
    /// it as one `edit: Kept N play-mode changes` checkpoint. Refuses while the
    /// scene is playing (`PlayInProgress`): Stop has to restore the world first.
    pub fn keepPlayChanges(self: Ops, allocator: std.mem.Allocator) Error!KeptPlayChanges {
        return self.vtable.keepPlayChanges(self.ctx, allocator);
    }
    /// **Publish from GitHub**: write `.github/workflows/zigame-publish.yml`
    /// (on every `v*` tag, one job per pinned platform builds and attaches the
    /// game) and make it one `edit:` checkpoint. Publishes nothing itself.
    /// `NotSupported` when the engine pins no runtime for a platform asked
    /// for (or for any), `InvalidField` over a workflow zigame did not write,
    /// `PlayInProgress` while playing.
    pub fn writePublishWorkflow(self: Ops, allocator: std.mem.Allocator, request: PublishWorkflowRequest) Error!PublishWorkflowResult {
        return self.vtable.writePublishWorkflow(self.ctx, allocator, request);
    }
    /// **Regenerate the agent files**: the guide (`AGENTS.md` and
    /// `.claude/CLAUDE.md`, stamped with this engine's version and the digest
    /// of the descriptions it is built from), `.mcp.json` on the port it
    /// already names, and the Lua and testing references. A person's own text
    /// outside the guide's markers is kept byte for byte. No checkpoint: the
    /// next one carries the files. `NotSupported` on a read-only (packaged)
    /// project, `IoFailed` when a guide file cannot be read or written.
    pub fn writeAgentFiles(self: Ops) Error!AgentFilesResult {
        return self.vtable.writeAgentFiles(self.ctx);
    }
    /// **Build the native code**: compile `src/` with the
    /// pinned Zig when it changed (or `force`) and load it — in a live session
    /// the new library replaces the loaded one with the world kept. A compile
    /// error is an answer (`ok = false` and `path:line` diagnostics, the loaded
    /// build kept), not an error; `present = false` for a project without
    /// `src/root.zig`. `IoFailed` when the build folder cannot be written.
    pub fn buildNative(self: Ops, allocator: std.mem.Allocator, request: NativeBuildRequest) Error!NativeBuildResult {
        return self.vtable.buildNative(self.ctx, allocator, request);
    }
    /// **What this machine has for the art pipeline**: whether Blender
    /// is found and where, its version, whether zigame's add-on is in it and
    /// whether a window with it is listening, what `setup_blender` would
    /// install, and every `.blend` under `art/` with its `assets/` twin.
    pub fn blenderStatus(self: Ops, allocator: std.mem.Allocator) Error!BlenderStatus {
        return self.blenderStatusWith(allocator, .{});
    }
    /// `blenderStatus`, which may wait until Blender is done with the agent's jobs.
    pub fn blenderStatusWith(self: Ops, allocator: std.mem.Allocator, request: BlenderStatusRequest) Error!BlenderStatus {
        return self.vtable.blenderStatus(self.ctx, allocator, request);
    }
    /// **Set up Blender** (the person's; never a tool): find one, or download
    /// the pinned release from blender.org, check its SHA-256 against the
    /// pin, unpack it into zigame's per-user tools folder (never onto PATH),
    /// then write and enable zigame's add-on in that Blender's user scripts.
    /// A refusal is an answer (`installed = false`, `refused`) and keeps nothing.
    pub fn setupBlender(self: Ops, allocator: std.mem.Allocator, request: BlenderSetupRequest) Error!BlenderSetupResult {
        return self.vtable.setupBlender(self.ctx, allocator, request);
    }
    /// **Run Python in Blender** against a `.blend` under `art/` — a script,
    /// or a shipped pipeline stage with parameters — headless with autoexec
    /// off, or in the connected window. Code outside the Lua sandbox: the
    /// tool asks the person, and an untrusted project refuses it.
    pub fn blenderRun(self: Ops, allocator: std.mem.Allocator, request: BlenderRunRequest) Error!BlenderRunResult {
        return self.vtable.blenderRun(self.ctx, allocator, request);
    }
    /// **Render named views** of a `.blend` to PNGs under `.zigame/blender/`
    /// (never project content), answering their paths.
    pub fn blenderRender(self: Ops, allocator: std.mem.Allocator, request: BlenderRenderRequest) Error!BlenderRenderResult {
        return self.vtable.blenderRender(self.ctx, allocator, request);
    }
    /// **Export a `.blend` to glTF** under `assets/` (skin, clips, morph
    /// targets, vertex colours), read back by the engine's own loader so the
    /// answer says what the game will draw.
    pub fn blenderExport(self: Ops, allocator: std.mem.Allocator, request: BlenderExportRequest) Error!BlenderExportResult {
        return self.vtable.blenderExport(self.ctx, allocator, request);
    }
    /// **The shipped stages** (`blender_stages`): each with its line, or one
    /// stage's parameters with their types, defaults and what each does.
    pub fn blenderStages(self: Ops, allocator: std.mem.Allocator, request: BlenderStagesRequest) Error!BlenderStagesResult {
        return self.vtable.blenderStages(self.ctx, allocator, request);
    }
    /// **One stage check** (`art_check_mesh` / `_rig` / `_animation`): the
    /// engine's own Blender script over the file, answering numbers and
    /// findings rather than a look.
    pub fn artCheck(self: Ops, allocator: std.mem.Allocator, kind: ArtCheckKind, request: ArtCheckRequest) Error!ArtCheckResult {
        return self.vtable.artCheck(self.ctx, allocator, kind, request);
    }
    /// **Discard**: forget the list. A person's action — the values exist
    /// nowhere else, so it is never an MCP tool (`forbidden_tool_names`).
    pub fn discardPlayChanges(self: Ops) Error!u32 {
        return self.vtable.discardPlayChanges(self.ctx);
    }
    pub fn schema(self: Ops, allocator: std.mem.Allocator, component: ?[]const u8) Error![]const u8 {
        return self.vtable.schema(self.ctx, allocator, component);
    }
    /// **Ask the engine how to do something**: ranked hits over its
    /// components, script functions, tools, recipes, docs and shipped games,
    /// and the project's own files, in a few lines each. Caller frees.
    pub fn howTo(self: Ops, allocator: std.mem.Allocator, request: HowToRequest) Error![]const u8 {
        return self.vtable.howTo(self.ctx, allocator, request);
    }

    /// Queue an input for the **next stepped frame** (docs/TESTING.md).
    pub fn injectInput(self: Ops, request: InjectInputRequest) Error!void {
        return self.vtable.injectInput(self.ctx, request);
    }
    /// Shake a controller (docs/PROJECT_FORMAT.md -> "Input map" -> "Rumble").
    /// Answers what it reached; the `rumble` trace row is written either way.
    pub fn rumble(self: Ops, request: RumbleRequest) Error!RumbleResult {
        return self.vtable.rumble(self.ctx, request);
    }

    /// Which controller drives which player at this machine, after moving one
    /// if it is asked to (docs/PROJECT_FORMAT.md -> "Gamepads").
    pub fn controllers(self: Ops, allocator: std.mem.Allocator, request: ControllersRequest) Error!ControllersResult {
        return self.vtable.controllers(self.ctx, allocator, request);
    }

    /// A player's own controls and options, after changing what the request
    /// names (docs/CONTROLS.md -> "The player's own settings").
    pub fn playerSettings(self: Ops, allocator: std.mem.Allocator, request: PlayerSettingsRequest) Error!PlayerSettings {
        return self.vtable.playerSettings(self.ctx, allocator, request);
    }

    /// What the project's sounds say in words, after changing what the request
    /// names (docs/AUDIO.md -> "Subtitles").
    pub fn subtitles(self: Ops, allocator: std.mem.Allocator, request: SubtitlesRequest) Error!Subtitles {
        return self.vtable.subtitles(self.ctx, allocator, request);
    }

    /// Which colours of a picture look alike to somebody who sees less red,
    /// green or blue (docs/CONTROLS.md -> "Colours").
    pub fn checkColorblind(self: Ops, allocator: std.mem.Allocator, request: ColorblindRequest) Error!ColorblindReport {
        return self.vtable.checkColorblind(self.ctx, allocator, request);
    }

    /// The state digest, the frame counter and (optionally) the entities.
    pub fn getState(self: Ops, allocator: std.mem.Allocator, request: StateRequest) Error!StateResult {
        return self.vtable.getState(self.ctx, allocator, request);
    }
    /// The event trace, filtered.
    pub fn events(self: Ops, allocator: std.mem.Allocator, filter: EventFilter) Error![]EventRecord {
        return self.vtable.events(self.ctx, allocator, filter);
    }
    /// Pixel statistics over a rectangle of a rendered frame.
    pub fn probePixels(self: Ops, request: ProbeRequest) Error!ProbeResult {
        return self.vtable.probePixels(self.ctx, request);
    }
    /// Run the project's scripted play tests.
    pub fn runTests(self: Ops, allocator: std.mem.Allocator, request: TestRunRequest) Error!TestRunResult {
        return self.vtable.runTests(self.ctx, allocator, request);
    }
    /// Measure frame time by system over N headless frames.
    pub fn bench(self: Ops, allocator: std.mem.Allocator, request: BenchRequest) Error!BenchResult {
        return self.vtable.bench(self.ctx, allocator, request);
    }
    /// Write the live world to `snapshots/<name>.json`.
    pub fn snapshot(self: Ops, request: SnapshotRequest) Error!void {
        return self.vtable.snapshot(self.ctx, request);
    }
    /// Make a snapshot the world, and the starting state of the next Play.
    pub fn loadSnapshot(self: Ops, name: []const u8) Error!void {
        return self.vtable.loadSnapshot(self.ctx, name);
    }
    /// Re-run a recorded `.replay` and report where (if anywhere) it diverged.
    /// It runs in a second `Session` on the same project, so nothing about the
    /// world you have open changes — not the frame counter, not the play state.
    pub fn replay(self: Ops, allocator: std.mem.Allocator, request: ReplayRequest) Error!ReplayResult {
        return self.vtable.replay(self.ctx, allocator, request);
    }
    /// What is in `snapshots/`, read from the headers alone.
    pub fn listSnapshots(self: Ops, allocator: std.mem.Allocator) Error![]SnapshotSummary {
        return self.vtable.listSnapshots(self.ctx, allocator);
    }
    /// What is in `replays/`, read from the headers alone.
    pub fn listReplays(self: Ops, allocator: std.mem.Allocator) Error![]ReplaySummary {
        return self.vtable.listReplays(self.ctx, allocator);
    }
    /// The frame times the session has been accumulating all along — the same
    /// numbers the editor's perf line shows. It measures nothing and changes
    /// nothing; `bench` is the one that runs frames.
    pub fn getTimings(self: Ops, allocator: std.mem.Allocator) Error!BenchResult {
        return self.vtable.getTimings(self.ctx, allocator);
    }

    pub fn fighterFrames(self: Ops, allocator: std.mem.Allocator, request: FighterFramesRequest) Error!FighterFramesResult {
        return self.vtable.fighterFrames(self.ctx, allocator, request);
    }

    pub fn bakeVat(self: Ops, allocator: std.mem.Allocator, request: BakeVatRequest) Error!BakeVatResult {
        return self.vtable.bakeVat(self.ctx, allocator, request);
    }
    /// **Render one model file the way the engine draws it** (`render_asset`):
    /// named views and a turntable to PNGs and a labelled contact sheet under
    /// `.zigame/captures/views/`, with the file's numbers.
    pub fn renderAsset(self: Ops, allocator: std.mem.Allocator, request: RenderAssetRequest) Error!RenderAssetResult {
        return self.vtable.renderAsset(self.ctx, allocator, request);
    }
    /// The perf overlay's numbers and the budget warnings (measures nothing).
    pub fn getPerf(self: Ops, allocator: std.mem.Allocator) Error!PerfResult {
        return self.vtable.getPerf(self.ctx, allocator);
    }
    /// **Why is it slow?** What a frame spends, on what and on whom, and what
    /// to do about it: as the game plays, or over a run nobody sees.
    pub fn perfReport(self: Ops, allocator: std.mem.Allocator, request: PerfReportRequest) Error!PerfReport {
        return self.vtable.perfReport(self.ctx, allocator, request);
    }
    /// **What holds the memory?** What a game keeps, on the graphics card and
    /// in RAM, by kind and by file, what grew, and what to do about it: of
    /// the session as it is, or over a run nobody sees.
    pub fn memoryReport(self: Ops, allocator: std.mem.Allocator, request: MemoryReportRequest) Error!MemoryReport {
        return self.vtable.memoryReport(self.ctx, allocator, request);
    }
    /// N sessions of this project through the simulated network, in this
    /// process: did they stay in sync (docs/NETWORKING.md)?
    pub fn netSimulate(self: Ops, allocator: std.mem.Allocator, request: NetSimulateRequest) Error!NetSimulateResult {
        return self.vtable.netSimulate(self.ctx, allocator, request);
    }
    /// The live network session's numbers; `NotSupported` with none.
    pub fn netStatus(self: Ops, allocator: std.mem.Allocator) Error!NetStatus {
        return self.vtable.netStatus(self.ctx, allocator);
    }
    /// How the players' last blows came out on this host, in words the caller
    /// frees.
    pub fn judgedShots(self: Ops, allocator: std.mem.Allocator, request: JudgedShotsRequest) Error![]u8 {
        return self.vtable.judgedShots(self.ctx, allocator, request);
    }
    /// Which player is told of which `Replicated` thing by the host's rules,
    /// and why not of the rest, in words the caller frees.
    pub fn whoIsTold(self: Ops, allocator: std.mem.Allocator, request: WhoIsToldRequest) Error![]u8 {
        return self.vtable.whoIsTold(self.ctx, allocator, request);
    }
    /// Open the request the game made in the agent's run, on the person's yes:
    /// `request` is its words unchanged ("join 127.0.0.1:4242", "host 4242").
    pub fn allowGameNetwork(self: Ops, allocator: std.mem.Allocator, request: []const u8) Error!GameNetworkAnswer {
        return self.vtable.allowGameNetwork(self.ctx, allocator, request);
    }
    /// Pick the model and/or reasoning effort the agent CLI starts with; with
    /// neither, the current choice. Strings in the answer are in `allocator`.
    pub fn setAgentModel(self: Ops, allocator: std.mem.Allocator, request: AgentModelRequest) Error!AgentModelChoice {
        return self.vtable.setAgentModel(self.ctx, allocator, request);
    }
    /// The saved frame budget as JSON (caller frees).
    pub fn getPerfSettings(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.getPerfSettings(self.ctx, allocator);
    }
    /// Save a partial `perf` object (`{"budget_ms":33.3}`; null resets).
    pub fn setPerfSettings(self: Ops, json: []const u8) Error!void {
        return self.vtable.setPerfSettings(self.ctx, json);
    }
    /// project.json's `net` as JSON (`{"tick_rate": 60}`), caller frees.
    pub fn getNetSettings(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.getNetSettings(self.ctx, allocator);
    }
    /// Save a partial `net` object (`{"tick_rate":30}`; null resets).
    pub fn setNetSettings(self: Ops, json: []const u8) Error!void {
        return self.vtable.setNetSettings(self.ctx, json);
    }
    /// Whether signing is set up on this machine, what with, whether a build
    /// would sign now, and what players meet either way (`package/signing.zig`).
    /// Holds no secret. Caller frees.
    pub fn getSigning(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.getSigning(self.ctx, allocator);
    }
    /// Merge `{"windows":{…},"macos":{…}}` into the person's own signing setup
    /// (a null field resets it, a null platform removes it). The CLI, the
    /// Settings page and the agent's `set_signing` tool — which asks the
    /// person for every write and never names a tool path — all call this.
    pub fn setSigning(self: Ops, json: []const u8) Error!void {
        return self.vtable.setSigning(self.ctx, json);
    }
    /// The Test button: sign a scratch program with the person's setup and
    /// check the signature the way the platform does (`signtool verify /pa`,
    /// `codesign --verify`). Answers `{platform, outcome, summary, detail,
    /// verified_with}`; outcome is passed, untrusted, failed, not_set_up or
    /// not_here. Caller frees.
    pub fn testSigning(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.testSigning(self.ctx, allocator);
    }
    /// **Is a newer zigame out?** The daily check's setting (`not_asked`,
    /// `on`, `off`), the last check's time, newest version and page, and
    /// whether this call fetched: only when the person turned the check on
    /// and a day has passed. It never turns the check on. Caller frees.
    pub fn checkEngineUpdate(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.checkEngineUpdate(self.ctx, allocator);
    }
    /// **Update and restart**: download, check and stage the newest zigame
    /// for this install, then close the editor, put it in place and start it
    /// again (docs/PACKAGING.md → "zigame updates itself"). Answers what
    /// started, or why this copy updates by hand. Caller frees.
    pub fn applyEngineUpdate(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.applyEngineUpdate(self.ctx, allocator);
    }
    /// **Go back** to the version the last update replaced (kept on disk, no
    /// download), restarting into it. Caller frees.
    pub fn rollbackEngineUpdate(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.rollbackEngineUpdate(self.ctx, allocator);
    }
    /// **The update channel**: `stable` (full releases only) or
    /// `pre-release` (betas and release candidates too), for the version
    /// check, Update and restart and the automatic download. Only a newer
    /// version is ever offered. Caller frees.
    pub fn setUpdateChannel(self: Ops, allocator: std.mem.Allocator, channel: []const u8) Error![]u8 {
        return self.vtable.setUpdateChannel(self.ctx, allocator, channel);
    }
    /// **The zigame versions side by side** (docs/PACKAGING.md → "Engines kept
    /// side by side"): the one running, the one the project names, the ones
    /// kept, the ones released, and a download under way. Asks nobody.
    /// Caller frees.
    pub fn listEngines(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.listEngines(self.ctx, allocator);
    }
    /// **Download a zigame version** and keep it beside the others, checked
    /// against what its release published. Answers at once; `listEngines`
    /// says how far it is. Caller frees.
    pub fn fetchEngine(self: Ops, allocator: std.mem.Allocator, version: []const u8) Error![]u8 {
        return self.vtable.fetchEngine(self.ctx, allocator, version);
    }
    /// **Keep the project's engine in the project** (`.zigame/engine/`), so it
    /// opens with no network. From this computer's store: nothing is fetched.
    /// Caller frees.
    pub fn keepEngine(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.keepEngine(self.ctx, allocator);
    }
    /// **An upgrade, tried on a copy before it is taken** (docs/PACKAGING.md →
    /// "Upgrading a project"): start one, play it again, report it, take it as
    /// one checkpoint or leave it. Caller frees.
    pub fn upgradeProject(self: Ops, allocator: std.mem.Allocator, request: UpgradeRequest) Error![]u8 {
        return self.vtable.upgradeProject(self.ctx, allocator, request);
    }
    /// **Whose behaviour the project has** (docs/PROJECT_FORMAT.md →
    /// "Behaviour"): every change with whether it is on, or one turned on or
    /// off as one `edit:` checkpoint. Caller frees.
    pub fn behaviour(self: Ops, allocator: std.mem.Allocator, request: BehaviourRequest) Error![]u8 {
        return self.vtable.behaviour(self.ctx, allocator, request);
    }
    /// **The project's sample saves** (docs/PROJECT_FORMAT.md → "Sample
    /// saves"): keep a saved game as one, or start the game and load each of
    /// them, and say what is lost. Caller frees.
    pub fn sampleSaves(self: Ops, allocator: std.mem.Allocator, request: SampleSavesRequest) Error![]u8 {
        return self.vtable.sampleSaves(self.ctx, allocator, request);
    }
    /// Move an entity under another (or to the root), optionally keeping its
    /// world transform.
    pub fn reparent(self: Ops, request: ReparentRequest) Error!void {
        return self.vtable.reparent(self.ctx, request);
    }
    /// Copy entities with their subtrees; returns the new roots.
    pub fn duplicate(self: Ops, allocator: std.mem.Allocator, entities: []const Entity) Error![]Entity {
        return self.vtable.duplicate(self.ctx, allocator, entities);
    }
    /// Every prefab file with its where-used counts.
    pub fn listPrefabs(self: Ops, allocator: std.mem.Allocator) Error![]PrefabSummary {
        return self.vtable.listPrefabs(self.ctx, allocator);
    }
    /// Save a subtree as `prefabs/<name>.json`; the subtree becomes its instance.
    pub fn makePrefab(self: Ops, allocator: std.mem.Allocator, request: MakePrefabRequest) Error!MadePrefab {
        return self.vtable.makePrefab(self.ctx, allocator, request);
    }
    /// A humanoid ragdoll (eleven bodies, ten joints) in the open scene;
    /// answers its root (docs/PHYSICS.md -> "Ragdolls").
    pub fn makeRagdoll(self: Ops, request: MakeRagdollRequest) Error!Entity {
        return self.vtable.makeRagdoll(self.ctx, request);
    }
    /// Shatter a `Breakable` into its pieces now (docs/PHYSICS.md ->
    /// "Destruction"); answers how many pieces it made.
    pub fn breakNow(self: Ops, entity: Entity) Error!u32 {
        return self.vtable.breakNow(self.ctx, entity);
    }
    /// An active ragdoll's strength, balance, limp switch and pose
    /// (docs/PHYSICS.md -> "Active ragdolls").
    pub fn ragdollPose(self: Ops, request: RagdollPoseRequest) Error!void {
        return self.vtable.ragdollPose(self.ctx, request);
    }

    /// Every crowd's units, ticks and per-phase cost (docs/SCALE.md).
    pub fn crowdStats(self: Ops, allocator: std.mem.Allocator) Error!CrowdStats {
        return self.vtable.crowdStats(self.ctx, allocator);
    }

    pub fn clothStats(self: Ops, allocator: std.mem.Allocator) Error!ClothStats {
        return self.vtable.clothStats(self.ctx, allocator);
    }

    /// Where a character's animation state machine is (docs/RENDERING.md →
    /// "State machines"): each layer's state, time and fade, its parameters,
    /// and the transitions of the last `request.frames` frames.
    pub fn animationStates(self: Ops, allocator: std.mem.Allocator, request: AnimationStatesRequest) Error!AnimationStatesReport {
        return self.vtable.animationStates(self.ctx, allocator, request);
    }

    /// An animation state machine as a graph in a PNG (docs/EDITOR.md → "The
    /// state graph"): a character's, lit where it is, or a machine file's.
    pub fn animationGraph(self: Ops, allocator: std.mem.Allocator, request: AnimationGraphRequest) Error!AnimationGraphResult {
        return self.vtable.animationGraph(self.ctx, allocator, request);
    }

    /// Every `LimbIk` limb: its goal, reach, contact drift and palm angle (docs/RENDERING.md).
    pub fn limbStats(self: Ops, allocator: std.mem.Allocator) Error!LimbStats {
        return self.vtable.limbStats(self.ctx, allocator);
    }

    /// Measure a creature and draw the findings. Call deinit on the result.
    pub fn checkCreature(self: Ops, allocator: std.mem.Allocator, request: CreatureRequest) Error!CreatureResult {
        return self.vtable.checkCreature(self.ctx, allocator, request);
    }

    /// What of the level can be walked on, and how its agents do
    /// (docs/NAVIGATION.md → "Seeing it"). `deinit` the answer.
    pub fn navReport(self: Ops, allocator: std.mem.Allocator, request: NavReportRequest) Error!NavReport {
        return self.vtable.navReport(self.ctx, allocator, request);
    }

    /// The way from one place to another, or why there is none. `deinit` the answer.
    pub fn navRoute(self: Ops, allocator: std.mem.Allocator, request: NavRouteRequest) Error!NavRoute {
        return self.vtable.navRoute(self.ctx, allocator, request);
    }

    /// Fit a physics body to a skinned model's bones and save it beside the
    /// model (docs/PHYSICS.md → "A body from a skeleton"), one `edit:`
    /// checkpoint. Free with `BodyReport.deinit`.
    pub fn makeBody(self: Ops, allocator: std.mem.Allocator, request: MakeBodyRequest) Error!BodyReport {
        return self.vtable.makeBody(self.ctx, allocator, request);
    }

    /// The body saved beside a skinned model: its parts, their joints and
    /// weights, and what is wrong with it. Free with `BodyReport.deinit`.
    pub fn getBody(self: Ops, allocator: std.mem.Allocator, request: GetBodyRequest) Error!BodyReport {
        return self.vtable.getBody(self.ctx, allocator, request);
    }

    /// Every character of the scene that can fall: what carries it, its body,
    /// how it lies, how it gets up, and why one can't. Free with
    /// `RagdollStats.deinit`.
    pub fn ragdollStats(self: Ops, allocator: std.mem.Allocator) Error!RagdollStats {
        return self.vtable.ragdollStats(self.ctx, allocator);
    }

    /// Turn a skinned character's bones by hand, hand a limb from IK to them
    /// or back, or keep the pose it stands in as a file (docs/RENDERING.md →
    /// "Bones turned by hand"); answers how it stands. Free with
    /// `PoseBonesReport.deinit`.
    pub fn poseBones(self: Ops, allocator: std.mem.Allocator, request: PoseBonesRequest) Error!PoseBonesReport {
        return self.vtable.poseBones(self.ctx, allocator, request);
    }

    /// Wear a model's shapes (blend shapes, morph targets) by name, and answer
    /// which it has and which are worn (docs/RENDERING.md → "Animation" → "Morph
    /// targets"). Free with `BlendShapesReport.deinit`.
    pub fn blendShapes(self: Ops, allocator: std.mem.Allocator, request: BlendShapesRequest) Error!BlendShapesReport {
        return self.vtable.blendShapes(self.ctx, allocator, request);
    }

    /// Have one model play the clips of another, whatever its proportions and
    /// its bones' names (docs/RENDERING.md → "Clips from another model");
    /// answers how each came over. Free with `BorrowClipsReport.deinit`.
    pub fn borrowClips(self: Ops, allocator: std.mem.Allocator, request: BorrowClipsRequest) Error!BorrowClipsReport {
        return self.vtable.borrowClips(self.ctx, allocator, request);
    }

    /// Units into a crowd, in a disc on the ground.
    pub fn crowdSpawn(self: Ops, request: CrowdSpawnRequest) Error!CrowdSpawnResult {
        return self.vtable.crowdSpawn(self.ctx, request);
    }
    /// Hurt or kill every unit within a radius of a point.
    pub fn crowdDamage(self: Ops, request: CrowdDamageRequest) Error!CrowdDamageResult {
        return self.vtable.crowdDamage(self.ctx, request);
    }
    /// The units within a radius of a point.
    pub fn crowdQuery(self: Ops, allocator: std.mem.Allocator, request: CrowdQueryRequest) Error!CrowdQueryResult {
        return self.vtable.crowdQuery(self.ctx, allocator, request);
    }
    /// A new instance of a prefab in the open world; answers its root.
    pub fn instantiate(self: Ops, request: InstantiateRequest) Error!Entity {
        return self.vtable.instantiate(self.ctx, request);
    }
    /// Write an instance's overrides into its prefab file.
    pub fn applyPrefab(self: Ops, allocator: std.mem.Allocator, request: ApplyPrefabRequest) Error!AppliedPrefab {
        return self.vtable.applyPrefab(self.ctx, allocator, request);
    }
    /// Put an instance, entity, component or field back to its prefab.
    pub fn revertOverrides(self: Ops, request: RevertOverridesRequest) Error!void {
        return self.vtable.revertOverrides(self.ctx, request);
    }

    /// Move, rotate or scale entities in one call (`Transform` only). Makes no
    /// checkpoint: the caller decides when a piece of work is finished.
    pub fn transform(self: Ops, request: TransformRequest) Error!void {
        return self.vtable.transform(self.ctx, request);
    }
    /// Replace what is selected. The editor mirrors this into its own selection.
    pub fn select(self: Ops, request: SelectRequest) Error!void {
        return self.vtable.select(self.ctx, request);
    }
    /// What is selected, with the entities' names.
    pub fn getSelection(self: Ops, allocator: std.mem.Allocator) Error!SelectionResult {
        return self.vtable.getSelection(self.ctx, allocator);
    }
    /// The debug-draw layers that are on: what the editor's preview draws over
    /// the picture and what a `screenshot` naming none of its own draws.
    pub fn getDebugDraw(self: Ops) Error!DebugDraw {
        return self.vtable.getDebugDraw(self.ctx);
    }
    /// Switch debug-draw layers on and off (view state: no file, no
    /// checkpoint); answers the set that is on afterwards.
    pub fn setDebugDraw(self: Ops, request: DebugDrawRequest) Error!DebugDraw {
        return self.vtable.setDebugDraw(self.ctx, request);
    }
    /// Show `change` in place of the game in the editor's preview (`none` is
    /// the game again), or null to change nothing; answers the one shown
    /// (docs/RENDERING.md → "Views of what a picture costs"). View state, as
    /// the layers are. A picture of one: `screenshot`'s `view`.
    pub fn debugView(self: Ops, change: ?DebugView) Error!DebugView {
        return self.vtable.debugView(self.ctx, change);
    }

    // ─── Checkpoint history (docs/HISTORY.md) ────────────────────────────
    //
    // Read-only calls answer in any state. The six that rewrite the working
    // tree — `rollback`, `returnToLatest`, `switchTo`, `makeMainLine`,
    // `restoreAside` and, by writing a tag, nothing else — save the open scene
    // when the choice says `save_first`, refuse while Play is on
    // (`error.PlayInProgress`) and reload the world from disk afterwards.

    /// The checkpoint list, newest first, with head / effective head / branch /
    /// main line. Free with `log.deinit()`.
    pub fn history(self: Ops, allocator: std.mem.Allocator, options: HistoryOptions) HistoryError!HistoryLog {
        return self.vtable.history(self.ctx, allocator, options);
    }
    /// Begin the history of a project that has none (`error.NotARepository`
    /// above): what is in its folder now is the first checkpoint. An empty
    /// `commit` says that there is a history already, and nothing was done.
    pub fn startHistory(self: Ops, allocator: std.mem.Allocator) HistoryError!CheckpointResult {
        return self.vtable.startHistory(self.ctx, allocator);
    }
    /// What rolling back to `id` would change, delete and restore. Touches
    /// nothing; it is what the confirmation card renders.
    pub fn planRollback(self: Ops, allocator: std.mem.Allocator, id: []const u8) HistoryError!RollbackPlan {
        return self.vtable.planRollback(self.ctx, allocator, id);
    }
    /// Restore an older checkpoint's tree as a NEW commit. Human action, never
    /// an MCP tool. Refuses without the choices its plan needs.
    pub fn rollback(self: Ops, allocator: std.mem.Allocator, request: RollbackRequest) HistoryError!RollbackResult {
        return self.vtable.rollback(self.ctx, allocator, request);
    }
    /// Roll forward to the checkpoint the first rollback left. Human action.
    pub fn returnToLatest(self: Ops, allocator: std.mem.Allocator, choices: RollbackChoices) HistoryError!RollbackResult {
        return self.vtable.returnToLatest(self.ctx, allocator, choices);
    }
    /// Tag a checkpoint with a human name; returns its slug (caller frees).
    pub fn saveVersion(self: Ops, allocator: std.mem.Allocator, request: SaveVersionRequest) HistoryError![]u8 {
        return self.vtable.saveVersion(self.ctx, allocator, request);
    }
    /// Every named version, newest tag first. Free with `deinit()`.
    pub fn listVersions(self: Ops, allocator: std.mem.Allocator) HistoryError!VersionList {
        return self.vtable.listVersions(self.ctx, allocator);
    }
    /// Delete a named version (the checkpoint stays). Human action.
    pub fn deleteVersion(self: Ops, allocator: std.mem.Allocator, name: []const u8) HistoryError!void {
        return self.vtable.deleteVersion(self.ctx, allocator, name);
    }
    /// Branch off a checkpoint without switching; returns the slug (caller frees).
    pub fn fork(self: Ops, allocator: std.mem.Allocator, request: ForkRequest) HistoryError![]u8 {
        return self.vtable.fork(self.ctx, allocator, request);
    }
    /// Every fork with its ahead/behind counts. Free with `deinit()`.
    pub fn listForks(self: Ops, allocator: std.mem.Allocator) HistoryError!ForkList {
        return self.vtable.listForks(self.ctx, allocator);
    }
    /// What switching to a fork would change, delete and restore.
    pub fn planSwitch(self: Ops, allocator: std.mem.Allocator, fork_name: []const u8) HistoryError!RollbackPlan {
        return self.vtable.planSwitch(self.ctx, allocator, fork_name);
    }
    /// Check a fork out. Human action, never an MCP tool.
    pub fn switchTo(self: Ops, allocator: std.mem.Allocator, request: SwitchRequest) HistoryError!SwitchResult {
        return self.vtable.switchTo(self.ctx, allocator, request);
    }
    /// Promote the checked-out fork to the main line, keeping the old main line
    /// as a fork of its own. Human action.
    pub fn makeMainLine(self: Ops, allocator: std.mem.Allocator, fork_name: []const u8) HistoryError!MakeMainLineResult {
        return self.vtable.makeMainLine(self.ctx, allocator, fork_name);
    }
    /// "Keep both": changes nothing, and reports the two branches and their
    /// tips so the UI has one place to read what "both" means.
    pub fn keepBoth(self: Ops, allocator: std.mem.Allocator, fork_name: []const u8) HistoryError!KeepBothResult {
        return self.vtable.keepBoth(self.ctx, allocator, fork_name);
    }
    /// File-level and entity-level differences between two revisions.
    pub fn compare(self: Ops, allocator: std.mem.Allocator, request: CompareRequest) HistoryError!Comparison {
        return self.vtable.compare(self.ctx, allocator, request);
    }
    /// The sets of files that were kept aside (`history/written_over.zig` too).
    pub fn listAside(self: Ops, allocator: std.mem.Allocator) HistoryError!AsideList {
        return self.vtable.listAside(self.ctx, allocator);
    }
    /// Put a kept-aside set back and commit it, but for what was in no checkpoint. Human action.
    pub fn restoreAside(self: Ops, allocator: std.mem.Allocator, id: []const u8) HistoryError!RestoreResult {
        return self.vtable.restoreAside(self.ctx, allocator, id);
    }
    /// Delete one kept-aside set for good. Whoever offers it asks the person first.
    pub fn deleteAside(self: Ops, allocator: std.mem.Allocator, id: []const u8) HistoryError!DeletedAside {
        return self.vtable.deleteAside(self.ctx, allocator, id);
    }

    /// Evaluate one line of Lua against the live world (read-only unless the
    /// person's console asks otherwise).
    pub fn eval(self: Ops, allocator: std.mem.Allocator, request: EvalRequest) Error!EvalResult {
        return self.vtable.eval(self.ctx, allocator, request);
    }

    /// Run a chunk of Lua with the scripts' API against the live world (the
    /// agent's writing door, D24 as amended). Free the result with `deinit`.
    pub fn runLua(self: Ops, allocator: std.mem.Allocator, request: RunLuaRequest) Error!RunLuaResult {
        return self.vtable.runLua(self.ctx, allocator, request);
    }

    // ─── Publishing ────────────────────────────────────────────────

    /// `project.json` → `publish` with its defaults (JSON; caller frees).
    pub fn getPublishSettings(self: Ops, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.getPublishSettings(self.ctx, allocator);
    }
    /// Validate and save a partial `publish` patch.
    pub fn setPublishSettings(self: Ops, json: []const u8) Error!void {
        return self.vtable.setPublishSettings(self.ctx, json);
    }
    /// What a publish would do (version, changelog, targets, icon, butler)
    /// and what would refuse it. Free with `deinit`.
    pub fn planPublish(self: Ops, allocator: std.mem.Allocator, request: PublishRequest) PublishError!PublishPlan {
        return self.vtable.planPublish(self.ctx, allocator, request);
    }
    /// Build a release. Free the report with `deinit`.
    pub fn publish(self: Ops, allocator: std.mem.Allocator, request: PublishRequest) PublishError!PublishReport {
        return self.vtable.publish(self.ctx, allocator, request);
    }
    /// Push a built release to itch.io. The person's action only.
    pub fn uploadRelease(self: Ops, allocator: std.mem.Allocator, request: UploadRequest) PublishError!UploadReport {
        return self.vtable.uploadRelease(self.ctx, allocator, request);
    }
    /// Install butler when missing and log it in. The person's action only.
    pub fn connectItch(self: Ops, allocator: std.mem.Allocator, request: ConnectRequest) PublishError!ConnectReport {
        return self.vtable.connectItch(self.ctx, allocator, request);
    }
    /// Every package of the project and where it stands.
    pub fn listPackages(self: Ops, allocator: std.mem.Allocator) Error!PackageList {
        return self.vtable.listPackages(self.ctx, allocator);
    }
    /// Fetch and pin a package.
    pub fn addPackage(self: Ops, allocator: std.mem.Allocator, request: AddPackageRequest) PackageError!PackageChange {
        return self.vtable.addPackage(self.ctx, allocator, request);
    }
    /// Re-fetch an added package at a newer revision.
    pub fn updatePackage(self: Ops, allocator: std.mem.Allocator, request: UpdatePackageRequest) PackageError!PackageChange {
        return self.vtable.updatePackage(self.ctx, allocator, request);
    }
    /// Delete a package.
    pub fn removePackage(self: Ops, allocator: std.mem.Allocator, request: RemovePackageRequest) PackageError!PackageChange {
        return self.vtable.removePackage(self.ctx, allocator, request);
    }
    /// Every project tool.
    pub fn listProjectTools(self: Ops, allocator: std.mem.Allocator) Error!ProjectToolList {
        return self.vtable.listProjectTools(self.ctx, allocator);
    }
    /// Run a project tool.
    pub fn callProjectTool(self: Ops, allocator: std.mem.Allocator, request: CallProjectToolRequest) Error!ProjectToolResult {
        return self.vtable.callProjectTool(self.ctx, allocator, request);
    }
    /// What a `Planet` or `TerrainVolume` has streamed (docs/PROCGEN.md).
    /// Free with `Session.freePlanetStats`.
    pub fn planetStats(self: Ops, allocator: std.mem.Allocator, request: PlanetStatsRequest) Error![]PlanetStats {
        return self.vtable.planetStats(self.ctx, allocator, request);
    }
    /// Drop a world's built chunks in a region so they generate again.
    pub fn regenerateRegion(self: Ops, request: RegenerateRegionRequest) Error!RegenerateResult {
        return self.vtable.regenerateRegion(self.ctx, request);
    }
    /// One dig, fill or smooth of a world, remeshing only what it touches.
    pub fn editPlanet(self: Ops, request: EditPlanetRequest) Error!EditPlanetResult {
        return self.vtable.editPlanet(self.ctx, request);
    }
    /// Every tool the person always allows in the open project. The
    /// person's door only: never an MCP tool (`forbidden_tool_names`).
    pub fn listPermissions(self: Ops, allocator: std.mem.Allocator) Error!PermissionList {
        return self.vtable.listPermissions(self.ctx, allocator);
    }
    /// Forget every always-allowed tool of the open project; the person's door only.
    pub fn resetPermissions(self: Ops) Error!u32 {
        return self.vtable.resetPermissions(self.ctx);
    }
    /// Always allow or always deny a tool, here or in every project;
    /// the person's door only.
    pub fn addPermission(self: Ops, rule: PermissionRule) Error!PermissionAdded {
        return self.vtable.addPermission(self.ctx, rule);
    }
    /// Take a tool off one list; the person's door only.
    pub fn removePermission(self: Ops, rule: PermissionRule) Error!bool {
        return self.vtable.removePermission(self.ctx, rule);
    }
    /// Skip every permission prompt in the open project, or stop. Only
    /// a trusted project turns it on; the person's door only, never an agent's.
    pub fn setPermissionBypass(self: Ops, on: bool) Error!BypassAnswer {
        return self.vtable.setPermissionBypass(self.ctx, on);
    }
    /// Many files, a folder or a ZIP into `assets/` in one call and one
    /// checkpoint (docs/ASSETS.md → "Importing a kit"). Free with `deinit`.
    pub fn importAssets(self: Ops, allocator: std.mem.Allocator, request: ImportAssetsRequest) Error!ImportAssetsResult {
        return self.vtable.importAssets(self.ctx, allocator, request);
    }
    /// Download one `https://` URL and import it as `importAssets` does.
    pub fn fetchAsset(self: Ops, allocator: std.mem.Allocator, request: FetchAssetRequest) Error!ImportAssetsResult {
        return self.vtable.fetchAsset(self.ctx, allocator, request);
    }
    /// Record, forget or re-render where an asset came from (`credits.json`,
    /// `CREDITS.md`).
    pub fn creditAsset(self: Ops, request: CreditAssetRequest) Error!void {
        return self.vtable.creditAsset(self.ctx, request);
    }
    // ─── Tripo on the person's own account (docs/ASSETS.md → "Tripo") ─
    /// The free checks and the plan (`tripo_check`). Free with `deinit`.
    pub fn tripoCheck(self: Ops, allocator: std.mem.Allocator, request: TripoPicturesRequest) Error!TripoPlanResult {
        return self.vtable.tripoCheck(self.ctx, allocator, request);
    }
    /// Send the pictures to Tripo (`tripo_generate`). Free with `deinit`.
    pub fn tripoGenerate(self: Ops, allocator: std.mem.Allocator, request: TripoGenerateRequest) Error!TripoPlanResult {
        return self.vtable.tripoGenerate(self.ctx, allocator, request);
    }
    /// A job's state now (`tripo_poll`). Free with `deinit`.
    pub fn tripoPoll(self: Ops, allocator: std.mem.Allocator, request: TripoJobRequest) Error!TripoJobResult {
        return self.vtable.tripoPoll(self.ctx, allocator, request);
    }
    /// A finished job's files (`tripo_download`). Free with `deinit`.
    pub fn tripoDownload(self: Ops, allocator: std.mem.Allocator, request: TripoJobRequest) Error!TripoJobResult {
        return self.vtable.tripoDownload(self.ctx, allocator, request);
    }
    /// A downloaded job's model made into a GLB in Blender (`tripo_clean`).
    /// Free with `deinit`.
    pub fn tripoClean(self: Ops, allocator: std.mem.Allocator, request: TripoCleanRequest) Error!TripoJobResult {
        return self.vtable.tripoClean(self.ctx, allocator, request);
    }
    /// A downloaded job into `assets/` (`tripo_import`). Free with `deinit`.
    pub fn tripoImport(self: Ops, allocator: std.mem.Allocator, request: TripoImportRequest) Error!TripoJobResult {
        return self.vtable.tripoImport(self.ctx, allocator, request);
    }
    /// Every job and the budget (`tripo_jobs`). Free with `deinit`.
    pub fn tripoJobs(self: Ops, allocator: std.mem.Allocator) Error!TripoJobsResult {
        return self.vtable.tripoJobs(self.ctx, allocator);
    }
    /// Make a sound effect (docs/AUDIO.md → "Making sounds and music"). Free
    /// with `deinit`.
    pub fn makeSound(self: Ops, allocator: std.mem.Allocator, request: MakeSoundRequest) Error!MadeAudio {
        return self.vtable.makeSound(self.ctx, allocator, request);
    }
    /// Make a looping music track. Free with `deinit`.
    pub fn makeMusic(self: Ops, allocator: std.mem.Allocator, request: MakeMusicRequest) Error!MadeAudio {
        return self.vtable.makeMusic(self.ctx, allocator, request);
    }
    /// Turn an entity to look at a point or another entity.
    pub fn aim(self: Ops, request: AimRequest) Error!Aimed {
        return self.vtable.aim(self.ctx, request);
    }
    /// Place a table of entities and prefab instances in a scene (docs/PROJECT_FORMAT.md →
    /// "Placing many at once"). Free with `deinit`.
    pub fn place(self: Ops, allocator: std.mem.Allocator, request: PlaceRequest) Error!Placed {
        return self.vtable.place(self.ctx, allocator, request);
    }
    /// Put copies of a `ModelScatter`'s model in, take some out, or tell where they are. `deinit` the answer.
    pub fn copies(self: Ops, allocator: std.mem.Allocator, request: CopiesRequest) Error!Copies {
        return self.vtable.copies(self.ctx, allocator, request);
    }
    /// Play a list of moments and look at each: input, frames, pictures, what happened
    /// (docs/TESTING.md → "Play and look in one call"). Free with `deinit`.
    pub fn playLook(self: Ops, allocator: std.mem.Allocator, request: PlayLookRequest) Error!PlayLookResult {
        return self.vtable.playLook(self.ctx, allocator, request);
    }
    /// Read many entities with their components' fields in one call
    /// (docs/PROJECT_FORMAT.md → "Many entities in one call"). Free with `deinit`.
    pub fn getEntities(self: Ops, allocator: std.mem.Allocator, request: GetEntitiesRequest) Error!EntitiesRead {
        return self.vtable.getEntities(self.ctx, allocator, request);
    }
    /// Apply a list of entity edits all or nothing: a refused row is named in
    /// `refused` and nothing changes. Free with `deinit`.
    pub fn editEntities(self: Ops, allocator: std.mem.Allocator, request: EditEntitiesRequest) Error!EditedEntities {
        return self.vtable.editEntities(self.ctx, allocator, request);
    }
    /// Make a small PNG for a particle or a decal (docs/ASSETS.md → "Made assets"). Free
    /// with `deinit`.
    pub fn makeTexture(self: Ops, allocator: std.mem.Allocator, request: MakeTextureRequest) Error!MadeTexture {
        return self.vtable.makeTexture(self.ctx, allocator, request);
    }
    /// One time line in words, or every story file (docs/STORY.md). Free with `deinit`,
    /// as the three below.
    pub fn getTimeline(self: Ops, allocator: std.mem.Allocator, request: GetTimelineRequest) Error!TimelineAnswer {
        return self.vtable.getTimeline(self.ctx, allocator, request);
    }
    pub fn setTimeline(self: Ops, allocator: std.mem.Allocator, request: SetTimelineRequest) Error!TimelineAnswer {
        return self.vtable.setTimeline(self.ctx, allocator, request);
    }
    pub fn timelineStrip(self: Ops, allocator: std.mem.Allocator, request: TimelineStripRequest) Error!TimelineAnswer {
        return self.vtable.timelineStrip(self.ctx, allocator, request);
    }
    pub fn playTimeline(self: Ops, allocator: std.mem.Allocator, request: PlayTimelineRequest) Error!TimelineAnswer {
        return self.vtable.playTimeline(self.ctx, allocator, request);
    }
    /// Every effect there is, or one with its file (docs/EFFECTS.md). Free
    /// with `deinit`.
    pub fn effects(self: Ops, allocator: std.mem.Allocator, request: EffectsRequest) Error!EffectsReport {
        return self.vtable.effects(self.ctx, allocator, request);
    }
    /// A new effect file from a sentence, from another effect or from its own
    /// text (docs/EFFECTS.md → "Making one"). Free with `deinit`.
    pub fn makeEffect(self: Ops, allocator: std.mem.Allocator, request: MakeEffectRequest) Error!MadeEffect {
        return self.vtable.makeEffect(self.ctx, allocator, request);
    }
    /// Pictures of one effect from its start to its end, on one sheet
    /// (docs/EFFECTS.md → "Looking at one"). Free with `deinit`.
    pub fn effectStrip(self: Ops, allocator: std.mem.Allocator, request: EffectStripRequest) Error!EffectStrip {
        return self.vtable.effectStrip(self.ctx, allocator, request);
    }
    /// An effect's simulated smoke or fire as a sheet of frames
    /// (docs/EFFECTS.md → "Baking a sheet"). Free with `deinit`.
    pub fn bakeEffect(self: Ops, allocator: std.mem.Allocator, request: BakeEffectRequest) Error!BakedEffect {
        return self.vtable.bakeEffect(self.ctx, allocator, request);
    }
    pub fn laneNew(self: Ops, allocator: std.mem.Allocator, request: LaneNewRequest) Error!LaneAnswer {
        return self.vtable.laneNew(self.ctx, allocator, request);
    }
    pub fn laneLs(self: Ops, allocator: std.mem.Allocator) Error!LaneList {
        return self.vtable.laneLs(self.ctx, allocator);
    }
    pub fn laneStop(self: Ops, allocator: std.mem.Allocator, name: []const u8) Error!LaneAnswer {
        return self.vtable.laneStop(self.ctx, allocator, name);
    }
    pub fn laneRm(self: Ops, allocator: std.mem.Allocator, request: LaneRmRequest) Error!LaneAnswer {
        return self.vtable.laneRm(self.ctx, allocator, request);
    }
    pub fn mergeLane(self: Ops, allocator: std.mem.Allocator, request: MergeLaneRequest) Error!MergeLaneAnswer {
        return self.vtable.mergeLane(self.ctx, allocator, request);
    }
    pub fn laneKeep(self: Ops, allocator: std.mem.Allocator, request: LaneKeepRequest) Error!LaneKeepAnswer {
        return self.vtable.laneKeep(self.ctx, allocator, request);
    }
};

// ─── The MCP tool table (`api/tool_table.zig`) ───

pub const Tool = tool_table.Tool;
pub const tools = tool_table.tools;
pub const findTool = tool_table.find;
pub const toolNameToday = tool_table.nameToday;
pub const toolArgumentsToday = tool_table.argumentsToday;
pub const forbidden_tool_names = tool_table.forbidden_tool_names;
pub const Resource = tool_table.Resource;
pub const resources = tool_table.resources;

test {
    _ = @import("api/tool_table_tests.zig");
    _ = @import("api/play_look.zig");
    _ = @import("api/old_tools_tests.zig");
}
