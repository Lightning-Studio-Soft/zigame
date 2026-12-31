/// Engine core: re-exports all subsystems.
///
/// Layered modules (import individually for minimal deps):
///   - core.zig      → ECS, math, components, serialization (zero C deps)
///   - scene_mod.zig → Camera, Light, Mesh (no C deps)
///   - rendering.zig → GPU pipeline (requires wgpu)
///   - platform_mod.zig → Windowing (requires SDL3)
///   - procgen_mod.zig  → Terrain generation
///   - game.zig      → Game interface + runner
///
/// This file re-exports everything for convenience.
/// Games that import "zigame" get the full engine.

// ─── Game runner ─────────────────────────────────────────────────────────────

pub const game = @import("game.zig");

// ─── Core (ECS, math, components) ────────────────────────────────────────────

/// Math module — thin ergonomic layer over zmath SIMD.
pub const math = @import("math/vec.zig");

/// Transform: position + rotation + scale → model matrix.
pub const Transform = @import("math/transform.zig").Transform;

pub const gpu = struct {
    pub const wgpu = @import("wgpu");
    pub const device = @import("gpu/device.zig");
    pub const buffer = @import("gpu/buffer.zig");
    pub const pipeline = @import("gpu/pipeline.zig");
    pub const renderer = @import("gpu/renderer.zig");
    pub const gpu_types = @import("gpu/gpu_types.zig");
    pub const forward_pipeline = @import("gpu/forward_pipeline.zig");
    pub const cluster = @import("gpu/cluster.zig");
    pub const constants = @import("gpu/constants.zig");
    pub const shadow = @import("gpu/shadow_system.zig");
    pub const compute = @import("gpu/compute.zig");
    pub const world_renderer = @import("gpu/world_renderer.zig");
    pub const headless = @import("gpu/headless.zig");
    pub const hud = @import("gpu/hud.zig");
    pub const hud_dvui = @import("gpu/hud_dvui.zig");
    pub const model_views = @import("gpu/model_views.zig");
    pub const surface_format = @import("gpu/surface_format.zig");
    pub const adapter_class = @import("gpu/adapter_class.zig");
    pub const surface_present = @import("gpu/surface_present.zig");
    pub const submit = @import("gpu/submit.zig");

    pub const GpuDevice = device.GpuDevice;
    pub const Buffer = buffer.Buffer;
    pub const RenderPipeline = pipeline.RenderPipeline;
    pub const ClearColor = renderer.ClearColor;
    pub const renderFrame = renderer.renderFrame;
    pub const InstanceData = gpu_types.InstanceData;
    pub const SceneUniforms = gpu_types.SceneUniforms;
    pub const INITIAL_LIGHT_CAPACITY = constants.INITIAL_LIGHT_CAPACITY;
    pub const ForwardPipeline = forward_pipeline.ForwardPipeline;
    pub const ForwardConfig = forward_pipeline.ForwardConfig;
    pub const MeshBuffer = forward_pipeline.MeshBuffer;
    pub const DrawCommand = forward_pipeline.DrawCommand;
    pub const ClusterData = cluster.ClusterData;
    pub const ClusterOffset = cluster.ClusterOffset;
    pub const ShadowFrameData = shadow.ShadowFrameData;
    pub const buildShadowFrame = shadow.buildShadowFrame;
    pub const CLUSTER_X = constants.CLUSTER_X;
    pub const CLUSTER_Y = constants.CLUSTER_Y;
    pub const CLUSTER_Z = constants.CLUSTER_Z;
    pub const TOTAL_CLUSTERS = constants.TOTAL_CLUSTERS;
    pub const NEAR_OFFSET = constants.NEAR_OFFSET;
    pub const DEFAULT_SHADOW_MAP_SIZE = constants.DEFAULT_SHADOW_MAP_SIZE;
    pub const CSM_CASCADE_COUNT = constants.CSM_CASCADE_COUNT;
    pub const MAX_SHADOW_CASTING_LIGHTS = constants.MAX_SHADOW_CASTING_LIGHTS;
    pub const ComputePipeline = compute.ComputePipeline;
    pub const WorldRenderer = world_renderer.WorldRenderer;
    pub const ColorTarget = world_renderer.ColorTarget;
    pub const HeadlessDevice = headless.HeadlessDevice;
    pub const HudOverlay = hud_dvui.HudOverlay;
};

pub const scene = struct {
    pub const camera_mod = @import("scene/camera/camera.zig");
    pub const perspective = @import("scene/camera/perspective.zig");
    pub const orthographic = @import("scene/camera/orthographic.zig");
    pub const light_mod = @import("scene/light/light.zig");
    pub const directional = @import("scene/light/directional.zig");
    pub const point = @import("scene/light/point.zig");
    pub const spot = @import("scene/light/spot.zig");
    pub const mesh_mod = @import("scene/mesh/mesh.zig");
    pub const cube = @import("scene/mesh/cube.zig");
    pub const plane_mesh = @import("scene/mesh/plane.zig");
    pub const sphere_mesh = @import("scene/mesh/sphere.zig");
    pub const cylinder_mesh = @import("scene/mesh/cylinder.zig");
    pub const cone_mesh = @import("scene/mesh/cone.zig");
    pub const torus_mesh = @import("scene/mesh/torus.zig");
    pub const scene_builder = @import("scene/scene.zig");

    pub const Camera = camera_mod.Camera;
    pub const PerspectiveCamera = perspective.PerspectiveCamera;
    pub const OrthographicCamera = orthographic.OrthographicCamera;
    pub const Light = light_mod.Light;
    pub const GpuLight = light_mod.GpuLight;
    pub const LightKind = light_mod.LightKind;
    pub const DirectionalLight = directional.DirectionalLight;
    pub const PointLight = point.PointLight;
    pub const SpotLight = spot.SpotLight;
    pub const Mesh = mesh_mod.Mesh;
    pub const Vertex = mesh_mod.Vertex;
    pub const Scene = scene_builder.Scene;
    pub const SceneData = scene_builder.SceneData;
    pub const sphere = sphere_mesh.sphere;
    pub const cylinder = cylinder_mesh.cylinder;
    pub const cone = cone_mesh.cone;
    pub const torus = torus_mesh.torus;
};

pub const platform = struct {
    pub const window = @import("platform/window_sdl3.zig");
    pub const Window = window.Window;
};

pub const ecs = struct {
    pub const sparse_set = @import("ecs/sparse_set.zig");
    pub const world_mod = @import("ecs/world.zig");
    pub const component_meta_mod = @import("ecs/component_meta.zig");
    pub const component_registry_mod = @import("ecs/component_registry.zig");

    pub const SparseSet = sparse_set.SparseSet;
    pub const Entity = sparse_set.Entity;
    pub const null_entity = sparse_set.null_entity;
    pub const EntityAllocator = sparse_set.EntityAllocator;
    pub const World = world_mod.World;
    pub const Name = world_mod.Name;
    pub const Parent = world_mod.Parent;
    pub const Children = world_mod.Children;
    pub const ComponentMeta = component_meta_mod.ComponentMeta;
    pub const FieldDescriptor = component_meta_mod.FieldDescriptor;
    pub const FieldType = component_meta_mod.FieldType;
    pub const typeId = component_meta_mod.typeId;
    pub const ComponentRegistry = component_registry_mod.ComponentRegistry;
};

pub const components = @import("components/mod.zig");

pub const serialization = @import("scene/serialization.zig");

/// The agent host (docs/ARCHITECTURE.md "Agent host"): contract, CLI discovery,
/// the Claude Code stream parser and adapter (`agent.ClaudeHost`); see `core.zig`.
pub const agent = @import("core.zig").agent;

/// Host and join a live match using sockets or an external provider.
pub const net = @import("core.zig").net;

/// JSON Schema export and the plain-file project format (see `core.zig`).
pub const schema = @import("core.zig").schema;
pub const project = @import("core.zig").project;
pub const Project = project.Project;

/// The ops layer: the contract, the `Session` that implements it, the
/// `std.log` ring buffer and the cross-thread mailbox.
pub const ops = struct {
    pub const api = @import("ops/api.zig");
    pub const session = @import("ops/ops.zig");
    pub const log_buffer = @import("ops/log_buffer.zig");
    pub const mailbox = @import("ops/mailbox.zig");
    /// Levels, progress and the player's options, which a host follows.
    pub const gameflow = @import("ops/gameflow_ops.zig");
    pub const Session = session.Session;
    pub const Renderer = session.Renderer;
    pub const Mailbox = mailbox.Mailbox;
};

/// The `zigame` command line: parsing (`args`) and the runner (`commands`).
pub const cli = struct {
    pub const args = @import("cli/args.zig");
    pub const commands = @import("cli/commands.zig");
    pub const run = commands.run;
};

/// **The web game** (docs/WEB.md): one project driven a frame at a time by a
/// page; `src/web/host.zig` (the wasm32-wasi module root) exports it.
pub const web = @import("web/web.zig");

/// The standalone runtime (`zigame run`, and the entry Phase 6 packaging
/// reuses): the project in its own window with no editor, plus the host-side
/// key mapping the window and the editor preview both feed to scripts.
pub const runtime = struct {
    pub const standalone = @import("runtime/standalone.zig");
    pub const input_map = @import("runtime/input_map.zig");
    pub const sdl_keys = @import("runtime/sdl_keys.zig");
    /// The startup timeline `zigame run` prints (docs/TESTING.md -> "Targets").
    pub const startup = @import("runtime/startup.zig");

    pub const Options = standalone.Options;
    pub const Summary = standalone.Summary;
    pub const run = standalone.run;
};

/// Helpers another program on the engine needs as the engine's own code does.
pub const util = struct {
    /// A program's absolute path along `PATH`, and the environment a child
    /// gets: AGENTS.md's "Never spawn a bare program name".
    pub const program_path = @import("util/program_path.zig");
    /// `detach`, before SDL starts: SDL's Wayland backend `unsetenv`s the
    /// activation token, and the array std counted at start-up must not
    /// shrink under it (what `platform.Window.init` does for the editor).
    pub const libc_environ = @import("util/libc_environ.zig");
};

/// Dependency-free image codecs.
pub const image = struct {
    pub const png = @import("image/png.zig");
    pub const jpeg = @import("image/jpeg.zig");
    /// Either of the two, by its bytes: what every texture goes through.
    pub const picture = @import("image/picture.zig");
};

/// Asset import: the glTF 2.0 / GLB loader and path conventions (core), the GPU
/// texture and the cache the `WorldRenderer` owns (`docs/PROJECT_FORMAT.md` "Assets").
pub const assets = struct {
    pub const gltf = @import("assets/gltf.zig");
    pub const asset_path = @import("assets/asset_path.zig");
    pub const fixtures = @import("assets/fixtures.zig");
    pub const texture = @import("assets/texture.zig");
    pub const cache = @import("assets/cache.zig");

    pub const Model = gltf.Model;
    pub const Texture = texture.Texture;
    pub const AssetCache = cache.AssetCache;
};

pub const dvui = @import("dvui");

/// dvui-ds design system — themed widgets + tokens. Games use `zigame.ds.button(...)`.
pub const ds = @import("dvui_ds");

/// The editor shell: chat | preview, its panes, settings and the
/// `std.log` ring buffer the game binary installs as its `std_options.logFn`.
pub const editor = struct {
    pub const shell = @import("editor/shell.zig");
    pub const context = @import("editor/context.zig");
    pub const chat_pane = @import("editor/chat_pane.zig");
    pub const preview_pane = @import("editor/preview_pane.zig");
    pub const preview_scene = @import("editor/preview_scene.zig");
    pub const conversation = @import("editor/conversation.zig");
    pub const fake_conversation = @import("editor/fake_conversation.zig");
    pub const agent_session = @import("editor/agent_session.zig");
    /// A project's stack in the editor (session, MCP server, agent, shell);
    /// named here so its tests run — `game.zig` reaches it only in a body.
    pub const project_runtime = @import("editor/project_runtime.zig");
    pub const settings = @import("editor/settings.zig");
    /// The pixel-grid arithmetic every editor padding and border goes through:
    /// named here so its tests run.
    pub const layout = @import("editor/layout.zig");
    pub const log_buffer = @import("ops/log_buffer.zig");
    /// The editor's design tokens and its wrapped-sentence helper (`words`):
    /// what another program on the engine (CharLab's app) draws its own
    /// window with, so it looks like zigame and its headless shots match.
    pub const theme_dvui = @import("editor/theme_dvui.zig");
    /// A real dvui frame on a headless GPU device, driven frame by frame with
    /// injected input: what the editor's pane tests and UI shots draw
    /// through, and what another program's UI tests draw through too.
    pub const pane_test_harness = @import("editor/pane_test_harness.zig");

    pub const Shell = shell.Shell;
    pub const Context = context.Context;
    pub const Conversation = conversation.Conversation;
};

/// The MCP server (docs/ARCHITECTURE.md "MCP server"): Streamable
/// HTTP on 127.0.0.1, its tools and resources generated from the ops contract
/// (`mcp.api`), plus the in-memory stub ops for exercising clients.
pub const mcp = struct {
    pub const api = @import("ops/api.zig");
    pub const server = @import("mcp/server.zig");
    pub const jsonrpc = @import("mcp/jsonrpc.zig");
    pub const tools = @import("mcp/tools.zig");
    pub const resources = @import("mcp/resources.zig");
    pub const stub_ops = @import("mcp/stub_ops.zig");

    pub const Server = server.Server;
    pub const StubOps = stub_ops.StubOps;
};

pub const procgen = struct {
    // Submodules
    pub const noise = @import("procgen/noise.zig");
    pub const terrain = @import("procgen/terrain.zig");
    pub const sdf = @import("procgen/sdf/mod.zig");
    pub const generators = @import("procgen/generators/mod.zig");
    pub const meshing = @import("procgen/meshing/mod.zig");
    pub const chunk = @import("procgen/chunk/mod.zig");
    pub const gpu_terrain = @import("procgen/gpu/mod.zig");
    /// The procedural worlds (Phase 27, docs/PROCGEN.md).
    pub const planet = @import("procgen/planet.zig");
    pub const thread_pool = @import("util/thread_pool.zig");

    // Noise shortcuts
    pub const perlin2d = noise.perlin2d;
    pub const perlin3d = noise.perlin3d;
    pub const fbm2d = noise.fbm2d;
    pub const fbm3d = noise.fbm3d;
    pub const ridge2d = noise.ridge2d;
    pub const ridge3d = noise.ridge3d;
    pub const batchPerlin2d = noise.batchPerlin2d;
    pub const batchPerlin3d = noise.batchPerlin3d;
    pub const batchFbm2d = noise.batchFbm2d;
    pub const batchFbm3d = noise.batchFbm3d;

    // Legacy terrain
    pub const TerrainParams = terrain.TerrainParams;
    pub const generateTerrain = terrain.generateTerrain;

    // SDF framework (core types)
    pub const SdfVolume = sdf.SdfVolume;
    pub const Bounds = sdf.Bounds;
    pub const Shape = sdf.Shape;
    pub const CsgOp = sdf.CsgOp;
    pub const Modifier = sdf.Modifier;
    pub const SdfNode = sdf.SdfNode;
    pub const SdfScene = sdf.SdfScene;
    pub const Generator = sdf.Generator;
    pub const GeneratorParams = sdf.GeneratorParams;
    pub const SceneBasedGenerator = sdf.SceneBasedGenerator;

    // Built-in generators
    pub const PlanetGenerator = generators.PlanetGenerator;
    pub const PlanetParams = generators.PlanetParams;
    pub const SdfParams = generators.FlatTerrainParams;
    pub const generateSdf = generators.generateFlatTerrain;
    pub const generateSphereSdf = generators.generateSphereSdf;

    // Meshing
    pub const extractMesh = meshing.extractMesh;

    // Chunk management
    pub const OctreeLod = chunk.OctreeLod;
    pub const LodConfig = chunk.LodConfig;
    pub const NodeKey = chunk.NodeKey;
    pub const VolumetricChunkManager = chunk.VolumetricChunkManager;
    pub const VolumetricConfig = chunk.VolumetricConfig;
    pub const ChunkManager = chunk.ChunkManager;
    pub const ChunkCoord = chunk.ChunkCoord;
    pub const Chunk = chunk.Chunk;

    // GPU terrain
    pub const GpuTerrainGenerator = gpu_terrain.GpuTerrainGenerator;
    pub const TerrainBackend = gpu_terrain.TerrainBackend;
    pub const BackendKind = gpu_terrain.BackendKind;
    pub const SdfEvaluator = gpu_terrain.SdfEvaluator;
    pub const MeshExtractor = gpu_terrain.MeshExtractor;
    pub const GpuSdfParams = gpu_terrain.GpuSdfParams;
    pub const GpuMeshParams = gpu_terrain.GpuMeshParams;
    pub const GpuMeshResult = gpu_terrain.GpuMeshResult;
    pub const composeSdfShader = gpu_terrain.composeSdfShader;

    // Thread pool
    pub const ThreadPool = thread_pool.ThreadPool;
};

// Tests
test "provider: native hosts can name providers, muxes and live sessions through zigame.net" {
    const api = @This();
    _ = api.net.Provider.init;
    _ = api.net.transport.Mux.init;
    _ = api.net.Live.host;
    _ = api.net.Live.join;
}

test {
    @import("std").testing.refAllDecls(@This());
    @import("std").testing.refAllDecls(editor);
    // `refAllDecls` is not recursive: a file reached only through one of the
    // namespace structs above (`gpu.compute`, `scene.orthographic`,
    // `procgen.gpu_terrain`, …) is never analysed, so its
    // `test { _ = @import("x_tests.zig"); }` block silently contributes
    // nothing. `core.zig` says the same about its own namespaces, and it is how
    // eighteen test files — the whole `procgen/` tree among them — were in this
    // build by no path at all (2026-09-06). Reference every member of these too.
    inline for (.{ gpu, scene, platform, procgen }) |namespace| {
        inline for (@typeInfo(namespace).@"struct".decl_names) |name| {
            _ = @field(namespace, name);
        }
    }
    _ = @import("runtime/standalone.zig");
    // The updater window (docs/PACKAGING.md -> "The updater window"): every
    // state drawn on the CPU, and its door, which never opens in a test.
    _ = @import("updater/view.zig");
    _ = @import("updater/window.zig");
    // `zigame-server`'s dispatch (`src/server_main.zig` is its own binary): its
    // tests run in this one too, so the reachability scan finds them.
    _ = @import("cli/server_commands.zig");
    // `zigame upgrade` opens a Session, so its tests ride here, not on the
    // parser's core-tier block (which must not reach `commands.zig`).
    _ = @import("cli/upgrade_commands.zig");
    // The commands of the input map, a player's own settings, the words of
    // sounds, colours and effects, for the same reason.
    _ = @import("cli/input_commands.zig");
    _ = @import("cli/player_commands.zig");
    _ = @import("cli/subtitle_commands.zig");
    _ = @import("cli/color_commands.zig");
    _ = @import("cli/effect_commands.zig");
    _ = @import("platform/system_voice.zig");
    // `refAllDecls` references a module's decls but does not pull in its `test`
    // blocks; the HUD's tests need naming here to run.
    _ = @import("gpu/hud.zig");
    _ = @import("gpu/hud_dvui.zig");
    _ = @import("image/png_stb_tests.zig");
    _ = @import("image/jpeg_stb_tests.zig");
    // The scene-graph tests (scene/scene_tests.zig) ride on scene.zig's own test block.
    _ = @import("scene/scene.zig");
    @import("std").testing.refAllDecls(mcp);
    // **Every `*_tests.zig` on disk is in this binary.** `refAllDecls` pulls in
    // no test blocks and a plain `@import` pulls in none either, so a test file
    // nobody names here compiles nothing and runs nothing while looking exactly
    // like a file full of passing tests. This scan asks `builtin.test_functions`
    // for each file on disk (docs/TESTING.md → "A test file nobody imports").
    _ = @import("test_reachability_tests.zig");
    // The Phase 9 gate as a scenario test (docs/ASSETS.md). It lives with the
    // ops it drives but needs the GPU tier for its pixel half, so it is named
    // HERE rather than from `ops.zig` — `zig build test` (core, no C deps)
    // could not compile `gpu/headless.zig` at all.
    _ = @import("ops/gate9_tests.zig");
    // Files the engine reaches only through a declaration no test block names. A filtered build
    // finds their tests as long as something it analyses happens to use them; named here, it always
    // does (docs/TESTING.md -> "A test file a filter cannot find"), which is what lets CI run GPU
    // tests by filters. `tools/graph plan --tier engine` lists any that is missing, and its
    // real-tree test fails on one.
    _ = @import("assets/cache.zig");
    _ = @import("assets/scatter_levels.zig");
    _ = @import("assets/texture.zig");
    _ = @import("cli/command_session.zig");
    _ = @import("cli/commands.zig");
    _ = @import("cli/nav_commands.zig");
    _ = @import("cli/launched_game.zig");
    _ = @import("cli/update_commands.zig");
    _ = @import("cli/agent_setup_command.zig");
    _ = @import("editor/account_form.zig");
    _ = @import("editor/accounts_settings.zig");
    _ = @import("editor/agent_card.zig");
    _ = @import("editor/agent_card_more.zig");
    _ = @import("editor/agent_sign_in.zig");
    _ = @import("cli/timeline_command.zig");
    _ = @import("editor/asset_drop.zig");
    _ = @import("editor/git_card.zig");
    _ = @import("editor/assets_sheet.zig");
    _ = @import("editor/asset_thumbs.zig");
    _ = @import("editor/blender_card.zig");
    _ = @import("editor/blender_jobs_card.zig");
    _ = @import("editor/camera_sheet.zig");
    _ = @import("editor/chat_turbo.zig");
    _ = @import("editor/closing_question.zig");
    _ = @import("editor/drawer_long_list.zig");
    _ = @import("editor/drawer_states.zig");
    _ = @import("editor/environment_card.zig");
    _ = @import("editor/feature_doors_tests.zig");
    _ = @import("editor/gizmo.zig");
    _ = @import("editor/history_cards.zig");
    _ = @import("editor/history_thumbs.zig");
    _ = @import("editor/host_look.zig");
    _ = @import("editor/import_card.zig");
    _ = @import("editor/inspect_drawer.zig");
    _ = @import("editor/mentions.zig");
    _ = @import("editor/picker_accounts.zig");
    _ = @import("editor/prefab_card_tests.zig");
    _ = @import("editor/prefab_card.zig");
    _ = @import("editor/prefabs_sheet.zig");
    _ = @import("editor/preview_copies.zig");
    _ = @import("editor/preview_pane.zig");
    _ = @import("editor/scene_tree.zig");
    _ = @import("editor/search_field.zig");
    _ = @import("editor/session_accounts.zig");
    _ = @import("editor/shortcuts.zig");
    _ = @import("editor/sign_in_panel.zig");
    _ = @import("editor/sign_in_ways.zig");
    _ = @import("editor/slash_commands.zig");
    _ = @import("editor/sound_sheet.zig");
    _ = @import("editor/tag_chip.zig");
    _ = @import("editor/thumbnail.zig");
    _ = @import("editor/tripo_card.zig");
    _ = @import("editor/trust_card.zig");
    _ = @import("editor/turn_summary.zig");
    _ = @import("editor/update_notice.zig");
    _ = @import("editor/upgrade_card.zig");
    _ = @import("gpu/color_pass.zig");
    _ = @import("gpu/environment_maps.zig");
    _ = @import("gpu/flat_render_tests.zig");
    _ = @import("gpu/frame_past.zig");
    _ = @import("gpu/frame_rate.zig");
    _ = @import("gpu/kept_models.zig");
    _ = @import("gpu/layer_change.zig");
    _ = @import("gpu/model_scatter.zig");
    _ = @import("gpu/older_look_render_tests.zig");
    _ = @import("gpu/moved_panes.zig");
    _ = @import("gpu/overlay_surface.zig");
    _ = @import("gpu/particle_pipeline.zig");
    _ = @import("gpu/passes.zig");
    _ = @import("gpu/post_effects.zig");
    _ = @import("gpu/effects_buffers.zig");
    _ = @import("gpu/effects_sim.zig");
    _ = @import("gpu/effects_draw.zig");
    _ = @import("gpu/effects_pictures.zig");
    _ = @import("gpu/effects_surfaces.zig");
    _ = @import("gpu/effects_screen.zig");
    _ = @import("gpu/effects_fluid.zig");
    _ = @import("gpu/effects_ahead.zig");
    _ = @import("gpu/effects_air.zig");
    _ = @import("gpu/effects_half.zig");
    _ = @import("gpu/effects_meter.zig");
    _ = @import("gpu/world_effects.zig");
    _ = @import("gpu/post_pipeline.zig");
    _ = @import("gpu/shadow_atlas.zig");
    _ = @import("gpu/light_depth.zig");
    _ = @import("gpu/light_picture.zig");
    _ = @import("gpu/far_parts.zig");
    _ = @import("gpu/shadow_contact.zig");
    _ = @import("gpu/shadow_cull.zig");
    _ = @import("gpu/small_particles.zig");
    _ = @import("gpu/sprite_motion.zig");
    _ = @import("gpu/sprite_pipeline.zig");
    _ = @import("gpu/sun_asks.zig");
    _ = @import("gpu/temporal_upscaler.zig");
    _ = @import("gpu/temporal_upscaler_tests.zig");
    _ = @import("gpu/velocity_pass.zig");
    _ = @import("gpu/bounced_light.zig");
    _ = @import("gpu/path_tracer.zig");
    _ = @import("gpu/trace_collect.zig");
    _ = @import("gpu/light_probes.zig");
    _ = @import("gpu/trace_pool.zig");
    _ = @import("gpu/trace_scene.zig");
    _ = @import("gpu/trace_tiles.zig");
    _ = @import("gpu/trace_visit.zig");
    _ = @import("gpu/world_camera.zig");
    _ = @import("gpu/world_instances.zig");
    _ = @import("gpu/world_lighting.zig");
    _ = @import("gpu/world_lightning.zig");
    _ = @import("gpu/world_motion.zig");
    _ = @import("lanes/person_door.zig");
    _ = @import("lanes/workers.zig");
    _ = @import("platform/gamepad.zig");
    _ = @import("runtime/sdl_keys.zig");
    _ = @import("runtime/typing_host.zig");
    // render_asset's pictures (docs/ASSETS.md -> "The engine's own views"): the views on a
    // real device, named here for the same reason as the gate above.
    _ = @import("ops/asset_render_gpu_tests.zig");
    // A time line's strip on a real device (docs/STORY.md -> "Seeing one"), for the same reason.
    _ = @import("ops/timeline_strip_render_tests.zig");
    // A strip of an effect's pictures (docs/EFFECTS.md -> "Looking at one"), named here for
    // the same reason.
    _ = @import("ops/effect_strip_gpu_tests.zig");
    // An upgrade's comparison on one real picture (docs/PACKAGING.md ->
    // "Upgrading a project"), named here for the same reason.
    _ = @import("ops/upgrade_ops_render_tests.zig");
    // Pictures the graphics card refuses, asked of the ops (docs/RENDERING.md -> "GPU
    // errors"), for the same reason.
    _ = @import("ops/refused_pictures_render_tests.zig");
    // The crowd's draw path (Phase 25, docs/SCALE.md): rows to pixels on a
    // real device, so it is named here rather than from `crowd/crowd.zig`.
    _ = @import("crowd/render_tests.zig");
    // FBX and OBJ into a .glb (docs/ASSETS.md -> "FBX and OBJ"): ufbx is linked into the zigame
    // executable and this tier, never the core tier.
    _ = @import("assets/fbx.zig");
    _ = @import("ops/model_import_tests.zig");
    // What `zigame build` says, beside a command that only this tier compiles.
    _ = @import("cli/build_commands_tests.zig");
    _ = @import("ops/tripo_fbx_tests.zig");
    // Two lanes with real worker processes: it starts the zigame
    // executable this build makes, which only this tier builds.
    _ = @import("lanes/workers_e2e_tests.zig");
    _ = @import("ops/test_children_e2e_tests.zig");
    _ = @import("util/open_file_limit_e2e_tests.zig");
    _ = @import("cli/start_history_e2e_tests.zig");
    // The person's edits in a lane's view, through its worker's control door.
    _ = @import("lanes/person_door_e2e_tests.zig");
    _ = @import("editor/lane_views_edit_e2e_tests.zig");
    _ = @import("ops/merge_lane_workers_tests.zig");
    _ = @import("editor/lanes_chat_e2e_tests.zig");
    _ = @import("lanes/codex_lanes_e2e_tests.zig");
    // The browser's `wgpu` module (docs/WEB.md -> "The WebGPU bridge") against the native
    // one: it needs zwgpu's translation, which only this tier has.
    _ = @import("web/wgpu_tests.zig");
    // The design system's faces a web build ships (`main.zig` hands them to package/web.zig):
    // dvui_ds is this tier's.
    _ = @import("web/faces.zig");
    // What a picture was made of, for the frame report. Named so a filter finds it.
    _ = @import("gpu/frame_costs.zig");
    _ = @import("gpu/held_memory.zig");
    _ = @import("gpu/measured_frame.zig");
    _ = @import("gpu/frame_view_reading.zig");
    _ = @import("gpu/frame_report_scene_tests.zig");
    _ = @import("gpu/frame_report_template_tests.zig");
    // No Entypo pictogram in what a game ships (THIRD_PARTY_NOTICES.md -> "Lucide icons"):
    // it scans this binary for dvui's Entypo data, so it needs dvui, this tier's.
    _ = @import("package/notices_icons_tests.zig");
    // The 3D models on a game's screens (docs/UI.md -> "A 3D model on a screen"), named here
    // for a filtered build to find their tests.
    _ = @import("gpu/model_stage.zig");
    _ = @import("gpu/model_views.zig");
}
