//! Built-in components for the game engine.
//!
//! Each component lives in its own file exposing `fields` + `meta` (built with
//! `component_meta.describe`, so every descriptor carries its byte layout). This
//! module re-exports them and provides `registerBuiltins()` to register all with
//! the ComponentRegistry, in the order scene files list them.
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldType = component_meta.FieldType;
pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const typeId = component_meta.typeId;

// ─── Component modules ──────────────────────────────────────────────────────

pub const transform_mod = @import("transform.zig");
pub const mesh_renderer_mod = @import("mesh_renderer.zig");
pub const camera_mod = @import("camera.zig");
pub const light_mod = @import("light.zig");
pub const tag_mod = @import("tag.zig");
pub const script_mod = @import("script.zig");
pub const spinner_mod = @import("spinner.zig");
pub const rigid_body_mod = @import("rigid_body.zig");
pub const collider_mod = @import("collider.zig");
pub const audio_source_mod = @import("audio_source.zig");
pub const audio_listener_mod = @import("audio_listener.zig");
pub const label_mod = @import("label.zig");
pub const character_body_mod = @import("character_body.zig");
pub const material_mod = @import("material.zig");
pub const animator_mod = @import("animator.zig");
pub const particle_emitter_mod = @import("particle_emitter.zig");
pub const sprite_mod = @import("sprite.zig");
pub const tilemap_mod = @import("tilemap.zig");
pub const post_process_mod = @import("post_process.zig");
pub const variables_mod = @import("variables.zig");
pub const timer_mod = @import("timer.zig");
pub const lifetime_mod = @import("lifetime.zig");
pub const trigger_mod = @import("trigger.zig");
pub const collectible_mod = @import("collectible.zig");
pub const mover_mod = @import("mover.zig");
pub const follow_camera_mod = @import("follow_camera.zig");
pub const health_mod = @import("health.zig");
pub const damage_mod = @import("damage.zig");
pub const hitbox_mod = @import("hitbox.zig");
pub const spawner_mod = @import("spawner.zig");
pub const projectile_mod = @import("projectile.zig");
pub const shooter_mod = @import("shooter.zig");
pub const checkpoint_mod = @import("checkpoint.zig");
pub const respawn_mod = @import("respawn.zig");
pub const door_mod = @import("door.zig");
pub const switch_mod = @import("switch_component.zig");
pub const scene_loader_mod = @import("scene_loader.zig");
pub const sprite_animator_mod = @import("sprite_animator.zig");
pub const music_mod = @import("music.zig");
pub const player_controller_mod = @import("player_controller.zig");
pub const persist_mod = @import("persist.zig");
pub const save_trigger_mod = @import("save_trigger.zig");
pub const ui_common = @import("ui_common.zig");
pub const panel_mod = @import("panel.zig");
pub const bar_mod = @import("bar.zig");
pub const image_mod = @import("ui_image.zig");
pub const button_mod = @import("button.zig");
pub const text_mod = @import("text.zig");
pub const screen_mod = @import("screen.zig");
pub const screens_mod = @import("screens.zig");
pub const save_slots_mod = @import("save_slots.zig");
pub const prefab_mod = @import("prefab.zig");
pub const environment_mod = @import("environment.zig");
pub const sub_scenes_mod = @import("sub_scenes.zig");
pub const joint_mod = @import("joint.zig");
pub const buoyancy_mod = @import("buoyancy.zig");
pub const vehicle_mod = @import("vehicle.zig");
pub const reverb_zone_mod = @import("reverb_zone.zig");
pub const audio_occlusion_mod = @import("audio_occlusion.zig");
pub const blend_tree_mod = @import("blend_tree.zig");
pub const foot_ik_mod = @import("foot_ik.zig");
pub const morph_mod = @import("morph.zig");
pub const lod_mod = @import("lod.zig");
pub const decal_mod = @import("decal.zig");
pub const light2d_mod = @import("light2d.zig");
pub const sprite_lighting_mod = @import("sprite_lighting.zig");
pub const terrain_mod = @import("terrain.zig");
pub const water_mod = @import("water.zig");
pub const reflection_probe_mod = @import("reflection_probe.zig");
pub const fog_volume_mod = @import("fog_volume.zig");
pub const weather_mod = @import("weather.zig");
pub const night_light_mod = @import("night_light.zig");
pub const clouds_mod = @import("clouds.zig");
pub const occluder_mod = @import("occluder.zig");
pub const planet_mod = @import("planet.zig");
pub const terrain_volume_mod = @import("terrain_volume.zig");
pub const outline_mod = @import("outline.zig");
pub const fur_mod = @import("fur.zig");
pub const face_shading_mod = @import("face_shading.zig");
pub const hit_flash_mod = @import("hit_flash.zig");

/// The presentation tick: a `HitFlash` fading, a `PostProcess`'s impact
/// frames counting down (docs/RENDERING.md -> "Presentation").
pub const presentation = @import("presentation.zig");
/// Which player drives an entity (docs/NETWORKING.md -> "Players").
pub const player_slot_mod = @import("player_slot.zig");
pub const fighter_mod = @import("fighter.zig");
pub const fight_stage_mod = @import("fight_stage.zig");
pub const fight_camera_mod = @import("fight_camera.zig");
pub const active_ragdoll_mod = @import("active_ragdoll.zig");
pub const grab_mod = @import("grab.zig");
pub const breakable_mod = @import("breakable.zig");
pub const rope_mod = @import("rope.zig");
pub const impact_sound_mod = @import("impact_sound.zig");
/// Keeps a playing world near zero for 32-bit floats (docs/PROCGEN.md -> "The floating origin").
pub const floating_origin_mod = @import("floating_origin.zig");
pub const crowd_mod = @import("crowd.zig");
pub const crowd_waves_mod = @import("crowd_waves.zig");
pub const replicated_mod = @import("replicated.zig");
pub const levels_mod = @import("levels.zig");
pub const level_select_mod = @import("level_select.zig");
pub const setting_mod = @import("setting.zig");
pub const credits_list_mod = @import("credits_list.zig");
pub const bone_attachment_mod = @import("bone_attachment.zig");
pub const cloth_mod = @import("cloth.zig");
pub const cloth_collider_mod = @import("cloth_collider.zig");
pub const animation_layers_mod = @import("animation_layers.zig");
pub const animation_states_mod = @import("animation_states.zig");
pub const terrain_materials_mod = @import("terrain_materials.zig");
pub const model_scatter_mod = @import("model_scatter.zig");
pub const ModelScatter = model_scatter_mod.ModelScatter;
pub const model_scatter_meta = model_scatter_mod.meta;
pub const terrain_scatter_mod = @import("terrain_scatter.zig");
pub const limb_ik_mod = @import("limb_ik.zig");
pub const input_context_mod = @import("input_context.zig");
pub const settings_page_mod = @import("settings_page.zig");
pub const team_mod = @import("team.zig");
pub const room_mod = @import("room.zig");
pub const surface_wear_mod = @import("surface_wear.zig");
pub const ui_list_mod = @import("ui_list.zig");
pub const show_when_mod = @import("show_when.zig");
pub const text_field_mod = @import("text_field.zig");
pub const slider_mod = @import("slider.zig");
pub const toggle_mod = @import("toggle.zig");
pub const tabs_mod = @import("tabs.zig");
pub const dropdown_mod = @import("dropdown.zig");
pub const tooltip_mod = @import("tooltip.zig");
pub const context_menu_mod = @import("context_menu.zig");
pub const draggable_mod = @import("draggable.zig");
pub const drop_slot_mod = @import("drop_slot.zig");
pub const window_mod = @import("window.zig");
pub const motion_mod = @import("motion.zig");
pub const model_view_mod = @import("model_view.zig");
pub const nav_agent_mod = @import("nav_agent.zig");
pub const nav_area_mod = @import("nav_area.zig");
pub const nav_link_mod = @import("nav_link.zig");
pub const nav_mesh_mod = @import("nav_mesh.zig");
pub const timeline_mod = @import("timeline.zig");
pub const talk_mod = @import("talk.zig");
pub const quests_mod = @import("quests.zig");
pub const ragdoll_mod = @import("ragdoll.zig");
pub const posed_bones_mod = @import("posed_bones.zig");
pub const effect_mod = @import("effect.zig");
pub const blend_shapes_mod = @import("blend_shapes.zig");

/// Not components themselves: the event bus behaviours emit into, the reaction
/// rows they carry, the box every volume behaviour notices things with, the
/// one-entity copy a `Spawner` and a `Shooter` make, and the one call that runs
/// a frame of them all (docs/ARCHITECTURE.md -> the tick order).
pub const event_bus = @import("event_bus.zig");
pub const reactions = @import("reactions.zig");
pub const behaviours = @import("behaviours.zig");
pub const volume = @import("volume.zig");
pub const clone = @import("clone.zig");

// ─── Type re-exports ────────────────────────────────────────────────────────

pub const Transform = transform_mod.Transform;
pub const MeshRenderer = mesh_renderer_mod.MeshRenderer;
pub const CameraComponent = camera_mod.CameraComponent;
pub const ProjectionMode = camera_mod.ProjectionMode;
pub const LightComponent = light_mod.LightComponent;
pub const LightKind = light_mod.LightKind;
pub const Tag = tag_mod.Tag;
pub const ScriptComponent = script_mod.ScriptComponent;
pub const Spinner = spinner_mod.Spinner;
pub const RigidBody = rigid_body_mod.RigidBody;
pub const MotionType = rigid_body_mod.MotionType;
pub const Collider = collider_mod.Collider;
pub const ColliderShape = collider_mod.ColliderShape;
pub const AudioSource = audio_source_mod.AudioSource;
pub const LoadMode = audio_source_mod.LoadMode;
pub const AttenuationModel = audio_source_mod.AttenuationModel;
pub const AudioListener = audio_listener_mod.AudioListener;
pub const CharacterBody = character_body_mod.CharacterBody;
pub const Label = label_mod.Label;
pub const MaterialComponent = material_mod.Material;
pub const Anchor = label_mod.Anchor;
/// The two faces the engine always has; anything else in `Label.font` is a
/// project font (docs/ASSETS.md -> "Fonts").
pub const builtin_sans = label_mod.builtin_sans;
pub const builtin_mono = label_mod.builtin_mono;
pub const Animator = animator_mod.Animator;
pub const ParticleEmitter = particle_emitter_mod.ParticleEmitter;
pub const ParticleShape = particle_emitter_mod.ParticleShape;
pub const ParticleBlend = particle_emitter_mod.ParticleBlend;
pub const SubEmitTrigger = particle_emitter_mod.SubEmitTrigger;
pub const ParticleCollision = particle_emitter_mod.ParticleCollision;
pub const ParticleRender = particle_emitter_mod.ParticleRender;
pub const ParticleSimulation = particle_emitter_mod.ParticleSimulation;
pub const Sprite = sprite_mod.Sprite;
pub const SpriteFilter = sprite_mod.Filter;
pub const Tilemap = tilemap_mod.Tilemap;
pub const TilemapFilter = tilemap_mod.Filter;
pub const TilemapSolid = tilemap_mod.Solid;
pub const PostProcess = post_process_mod.PostProcess;
pub const Tonemap = post_process_mod.Tonemap;
pub const Variables = variables_mod.Variables;
pub const Variable = variables_mod.Variable;
pub const VariableKind = variables_mod.Kind;
pub const Timer = timer_mod.Timer;
pub const TimerMode = timer_mod.Mode;
pub const Lifetime = lifetime_mod.Lifetime;
pub const Trigger = trigger_mod.Trigger;
pub const Collectible = collectible_mod.Collectible;
pub const Mover = mover_mod.Mover;
pub const MoverMode = mover_mod.Mode;
pub const MoverLoop = mover_mod.Loop;
pub const MoverPoint = mover_mod.Point;
pub const FollowCamera = follow_camera_mod.FollowCamera;
pub const FollowCameraPreset = follow_camera_mod.Preset;
pub const Health = health_mod.Health;
pub const Damage = damage_mod.Damage;
pub const Hitbox = hitbox_mod.Hitbox;
pub const Spawner = spawner_mod.Spawner;
pub const Projectile = projectile_mod.Projectile;
pub const Shooter = shooter_mod.Shooter;
pub const Checkpoint = checkpoint_mod.Checkpoint;
pub const Respawn = respawn_mod.Respawn;
pub const Door = door_mod.Door;
pub const Switch = switch_mod.Switch;
pub const SwitchTrigger = switch_mod.Trigger;
pub const SceneLoader = scene_loader_mod.SceneLoader;
pub const SpriteAnimator = sprite_animator_mod.SpriteAnimator;
pub const SpriteClip = sprite_animator_mod.Clip;
pub const Music = music_mod.Music;
pub const PlayerController = player_controller_mod.PlayerController;
pub const PlayerControllerPreset = player_controller_mod.Preset;
pub const Persist = persist_mod.Persist;
pub const SaveTrigger = save_trigger_mod.SaveTrigger;
pub const SaveTriggerMode = save_trigger_mod.Mode;
pub const Panel = panel_mod.Panel;
pub const Bar = bar_mod.Bar;
pub const Image = image_mod.Image;
pub const Button = button_mod.Button;
pub const Text = text_mod.Text;
pub const Screen = screen_mod.Screen;
pub const Screens = screens_mod.Screens;
pub const ScreenRow = screens_mod.Row;
pub const SaveSlots = save_slots_mod.SaveSlots;
pub const SaveSlotsMode = save_slots_mod.Mode;
/// The link every entity of a prefab instance carries.
pub const Prefab = prefab_mod.Prefab;
pub const Environment = environment_mod.Environment;
pub const EnvironmentSky = environment_mod.Sky;
pub const EnvironmentFog = environment_mod.Fog;
pub const EnvironmentShadowQuality = environment_mod.ShadowQuality;
pub const EnvironmentBouncedLight = environment_mod.BouncedLight;
pub const SubScenes = sub_scenes_mod.SubScenes;
pub const Joint = joint_mod.Joint;
pub const JointKind = joint_mod.JointKind;
pub const JointMotor = joint_mod.MotorMode;
pub const Buoyancy = buoyancy_mod.Buoyancy;
pub const Vehicle = vehicle_mod.Vehicle;
pub const VehicleDrive = vehicle_mod.Drive;
pub const ReverbZone = reverb_zone_mod.ReverbZone;
pub const AudioOcclusion = audio_occlusion_mod.AudioOcclusion;
pub const BlendTree = blend_tree_mod.BlendTree;
pub const BlendMode = blend_tree_mod.BlendMode;
pub const BlendMotion = blend_tree_mod.Motion;
pub const FootIk = foot_ik_mod.FootIk;
pub const Morph = morph_mod.Morph;
/// Distance-switched meshes for a `MeshRenderer` (docs/RENDERING.md -> "Level of detail").
pub const Lod = lod_mod.Lod;
/// A picture projected onto the opaque surfaces in a box (docs/RENDERING.md -> "Decals").
pub const Decal = decal_mod.Decal;
pub const DecalBlend = decal_mod.Blend;
/// A light for sprites and tile maps (docs/RENDERING.md -> "2D lighting").
pub const Light2D = light2d_mod.Light2D;
pub const Light2DKind = light2d_mod.Kind;
/// A sprite's normal map and its opt-out of 2D lighting.
pub const SpriteLighting = sprite_lighting_mod.SpriteLighting;
/// Noise-generated ground (docs/RENDERING.md -> "Terrain and water").
pub const Terrain = terrain_mod.Terrain;
/// A rectangle of moving water.
pub const Water = water_mod.Water;
/// A local reflection captured at the entity (docs/RENDERING.md -> "Reflection probes").
pub const ReflectionProbe = reflection_probe_mod.ReflectionProbe;
pub const FogVolume = fog_volume_mod.FogVolume;
/// The scene's weather: game state the tick moves (docs/RENDERING.md -> "Weather").
pub const Weather = weather_mod.Weather;
/// A lamp that comes on at dusk (docs/RENDERING.md -> "Lamps at dusk").
pub const NightLight = night_light_mod.NightLight;
/// The clouds of the scene's sky (docs/RENDERING.md -> "Clouds").
pub const Clouds = clouds_mod.Clouds;
/// A wall or floor that hides what is behind it from the draw lists (docs/RENDERING.md -> "Occlusion culling").
pub const Occluder = occluder_mod.Occluder;
/// A round world from a seed, streamed in chunks (docs/PROCGEN.md).
pub const Planet = planet_mod.Planet;
/// A flat, bounded, diggable ground from a seed (docs/PROCGEN.md).
pub const TerrainVolume = terrain_volume_mod.TerrainVolume;
pub const Outline = outline_mod.Outline;
pub const Fur = fur_mod.Fur;
pub const FaceShading = face_shading_mod.FaceShading;
pub const HitFlash = hit_flash_mod.HitFlash;
pub const MaterialModel = material_mod.Model;
pub const MaterialMapping = material_mod.Mapping;
pub const ImpactStyle = post_process_mod.ImpactStyle;
pub const PlayerSlot = player_slot_mod.PlayerSlot;
pub const Fighter = fighter_mod.Fighter;
pub const FightStage = fight_stage_mod.FightStage;
pub const FightCamera = fight_camera_mod.FightCamera;
/// A ragdoll that stands and holds a pose (docs/PHYSICS.md -> "Active ragdolls").
pub const ActiveRagdoll = active_ragdoll_mod.ActiveRagdoll;
pub const PoseTarget = active_ragdoll_mod.PoseTarget;
/// A hand that holds on (docs/PHYSICS.md -> "Grabbing").
pub const Grab = grab_mod.Grab;
/// A thing that shatters on impact (docs/PHYSICS.md -> "Destruction").
pub const Breakable = breakable_mod.Breakable;
/// A chain of links between two anchors (docs/PHYSICS.md -> "Ropes and cables").
pub const Rope = rope_mod.Rope;
/// What a body sounds like when it hits something (docs/PHYSICS.md -> "Impact audio").
pub const ImpactSound = impact_sound_mod.ImpactSound;
pub const ImpactPair = impact_sound_mod.Pair;
pub const FloatingOrigin = floating_origin_mod.FloatingOrigin;
pub const Replicated = replicated_mod.Replicated;
/// The game's levels in play order, and the screens that follow a level
/// (docs/PROJECT_FORMAT.md -> "Levels and progression").
pub const Levels = levels_mod.Levels;
pub const LevelsUnlock = levels_mod.Unlock;
/// The level select widget (docs/UI.md -> "The level select").
pub const LevelSelect = level_select_mod.LevelSelect;
/// One of the player's options on a screen: a volume or full screen.
pub const Setting = setting_mod.Setting;
/// The credits widget: one line per record of credits.json.
pub const Credits = credits_list_mod.Credits;
/// Many things of one kind on a screen, drawn through a template row.
pub const List = ui_list_mod.List;
/// A widget that is there, can be used or looks chosen only while something is so.
pub const ShowWhen = show_when_mod.ShowWhen;
pub const TextField = text_field_mod.TextField;
/// The four that hold a value (docs/UI.md -> "Values").
pub const Slider = slider_mod.Slider;
pub const Toggle = toggle_mod.Toggle;
pub const Tabs = tabs_mod.Tabs;
pub const Dropdown = dropdown_mod.Dropdown;
/// What a widget says of itself (docs/UI.md -> "Tooltips").
pub const Tooltip = tooltip_mod.Tooltip;
/// What can be done with it (docs/UI.md -> "Menus and questions").
pub const ContextMenu = context_menu_mod.ContextMenu;
pub const Draggable = draggable_mod.Draggable;
pub const DropSlot = drop_slot_mod.DropSlot;
pub const Window = window_mod.Window;
pub const Motion = motion_mod.Motion;
/// A live 3D model on a screen (docs/UI.md -> "A 3D model on a screen").
pub const ModelView = model_view_mod.ModelView;
pub const BoneAttachment = bone_attachment_mod.BoneAttachment;
pub const Cloth = cloth_mod.Cloth;
pub const ClothPreset = cloth_mod.Preset;
pub const ClothPinMode = cloth_mod.PinMode;
pub const ClothCollider = cloth_collider_mod.ClothCollider;
pub const ClothColliderKind = cloth_collider_mod.Kind;
/// More clips or blend trees over the `Animator`'s, each on its own bones.
pub const AnimationLayers = animation_layers_mod.AnimationLayers;
pub const AnimationLayer = animation_layers_mod.Layer;
pub const AnimationLayerMode = animation_layers_mod.LayerMode;
/// A character's animation state machine: where each of its layers is, and its parameters.
pub const AnimationStates = animation_states_mod.AnimationStates;
pub const AnimationLayerState = animation_states_mod.LayerState;
pub const AnimationStatesParameter = animation_states_mod.Parameter;
pub const AnimationStatesTaken = animation_states_mod.Taken;
/// Up to eight surface materials over a height-mapped Terrain (docs/RENDERING.md -> "Ground materials").
pub const TerrainMaterials = terrain_materials_mod.TerrainMaterials;
/// Grass, rocks and trees grown on a height-mapped Terrain by rule (docs/RENDERING.md -> "What grows on the ground").
pub const TerrainScatter = terrain_scatter_mod.TerrainScatter;
/// One row of `TerrainMaterials`.
pub const GroundMaterial = terrain_materials_mod.GroundMaterial;
/// One rule of `TerrainScatter`.
pub const ScatterRule = terrain_scatter_mod.ScatterRule;
/// Hands and feet that reach, find surfaces, plant and step; the body follows; the head looks.
pub const LimbIk = limb_ik_mod.LimbIk;
pub const LimbIkLimb = limb_ik_mod.Limb;
pub const LimbIkMode = limb_ik_mod.LimbMode;
/// What a player is doing, for the input map's contexts.
pub const InputContext = input_context_mod.InputContext;
pub const SettingsPage = settings_page_mod.SettingsPage;
/// Whose side an entity and everything under it is on, by name.
pub const Team = team_mod.Team;
/// A box of the level whose replicated things are told only to who is in it.
pub const Room = room_mod.Room;
/// Whom a `Replicated` thing is for.
pub const Audience = replicated_mod.Audience;
pub const SurfaceWear = surface_wear_mod.SurfaceWear;
/// Finds its own way over the level and walks it (docs/NAVIGATION.md).
pub const NavAgent = nav_agent_mod.NavAgent;
/// Ground dearer to walk on, cheaper, or closed.
pub const NavArea = nav_area_mod.NavArea;
/// A way between two places that is not walked: a ladder, a jump, a door.
pub const NavLink = nav_link_mod.NavLink;
/// How the walkable ground of a level is found.
pub const NavMesh = nav_mesh_mod.NavMesh;
/// Plays a scene from a time line file: cameras, moves, clips, sounds, subtitles and events (docs/STORY.md).
pub const Timeline = timeline_mod.Timeline;
pub const Talk = talk_mod.Talk;
pub const Quests = quests_mod.Quests;
/// A skinned character that goes limp and gets up again.
pub const Ragdoll = ragdoll_mod.Ragdoll;
pub const RagdollState = ragdoll_mod.State;
pub const RagdollSide = ragdoll_mod.Side;
/// Bones turned by hand, over what the clips do or added to it.
pub const PosedBones = posed_bones_mod.PosedBones;
pub const PosedBone = posed_bones_mod.Bone;
pub const BoneMode = posed_bones_mod.BoneMode;
/// An effect file this entity plays (docs/EFFECTS.md).
pub const Effect = effect_mod.Effect;
/// The shapes a character wears by name, as many as a script drives.
pub const BlendShapes = blend_shapes_mod.BlendShapes;
pub const WornShape = blend_shapes_mod.WornShape;
pub const SizeMode = ui_common.SizeMode;
pub const UiLayout = ui_common.Layout;
pub const BarDirection = ui_common.Direction;
pub const ImageFit = ui_common.Fit;
pub const TextAlign = ui_common.TextAlign;
pub const TextWeight = ui_common.Weight;
pub const Reaction = reactions.Row;
pub const ReactionAction = reactions.Action;
pub const EventKind = event_bus.Kind;
pub const EventBus = event_bus.Bus;
pub const GameEvent = event_bus.Event;

// ─── Metadata re-exports ────────────────────────────────────────────────────

pub const transform_meta = transform_mod.meta;
pub const mesh_renderer_meta = mesh_renderer_mod.meta;
pub const camera_meta = camera_mod.meta;
pub const light_meta = light_mod.meta;
pub const tag_meta = tag_mod.meta;
pub const script_meta = script_mod.meta;
pub const spinner_meta = spinner_mod.meta;
pub const rigid_body_meta = rigid_body_mod.meta;
pub const collider_meta = collider_mod.meta;
pub const audio_source_meta = audio_source_mod.meta;
pub const audio_listener_meta = audio_listener_mod.meta;
pub const label_meta = label_mod.meta;
pub const character_body_meta = character_body_mod.meta;
pub const material_meta = material_mod.meta;
pub const animator_meta = animator_mod.meta;
pub const particle_emitter_meta = particle_emitter_mod.meta;
pub const sprite_meta = sprite_mod.meta;
pub const tilemap_meta = tilemap_mod.meta;
pub const post_process_meta = post_process_mod.meta;
pub const variables_meta = variables_mod.meta;
pub const timer_meta = timer_mod.meta;
pub const lifetime_meta = lifetime_mod.meta;
pub const trigger_meta = trigger_mod.meta;
pub const collectible_meta = collectible_mod.meta;
pub const mover_meta = mover_mod.meta;
pub const follow_camera_meta = follow_camera_mod.meta;
pub const health_meta = health_mod.meta;
pub const damage_meta = damage_mod.meta;
pub const hitbox_meta = hitbox_mod.meta;
pub const spawner_meta = spawner_mod.meta;
pub const projectile_meta = projectile_mod.meta;
pub const shooter_meta = shooter_mod.meta;
pub const checkpoint_meta = checkpoint_mod.meta;
pub const respawn_meta = respawn_mod.meta;
pub const door_meta = door_mod.meta;
pub const switch_meta = switch_mod.meta;
pub const scene_loader_meta = scene_loader_mod.meta;
pub const sprite_animator_meta = sprite_animator_mod.meta;
pub const music_meta = music_mod.meta;
pub const player_controller_meta = player_controller_mod.meta;
pub const persist_meta = persist_mod.meta;
pub const save_trigger_meta = save_trigger_mod.meta;
pub const panel_meta = panel_mod.meta;
pub const bar_meta = bar_mod.meta;
pub const image_meta = image_mod.meta;
pub const button_meta = button_mod.meta;
pub const text_meta = text_mod.meta;
pub const screen_meta = screen_mod.meta;
pub const screens_meta = screens_mod.meta;
pub const save_slots_meta = save_slots_mod.meta;
pub const prefab_meta = prefab_mod.meta;
pub const environment_meta = environment_mod.meta;
pub const sub_scenes_meta = sub_scenes_mod.meta;
pub const joint_meta = joint_mod.meta;
pub const buoyancy_meta = buoyancy_mod.meta;
pub const vehicle_meta = vehicle_mod.meta;
pub const reverb_zone_meta = reverb_zone_mod.meta;
pub const audio_occlusion_meta = audio_occlusion_mod.meta;
pub const blend_tree_meta = blend_tree_mod.meta;
pub const foot_ik_meta = foot_ik_mod.meta;
pub const morph_meta = morph_mod.meta;
pub const lod_meta = lod_mod.meta;
pub const decal_meta = decal_mod.meta;
pub const light2d_meta = light2d_mod.meta;
pub const sprite_lighting_meta = sprite_lighting_mod.meta;
pub const terrain_meta = terrain_mod.meta;
pub const water_meta = water_mod.meta;
pub const reflection_probe_meta = reflection_probe_mod.meta;
pub const fog_volume_meta = fog_volume_mod.meta;
pub const weather_meta = weather_mod.meta;
pub const night_light_meta = night_light_mod.meta;
pub const clouds_meta = clouds_mod.meta;
pub const occluder_meta = occluder_mod.meta;
pub const planet_meta = planet_mod.meta;
pub const terrain_volume_meta = terrain_volume_mod.meta;
pub const outline_meta = outline_mod.meta;
pub const fur_meta = fur_mod.meta;
pub const face_shading_meta = face_shading_mod.meta;
pub const hit_flash_meta = hit_flash_mod.meta;
pub const player_slot_meta = player_slot_mod.meta;
pub const fighter_meta = fighter_mod.meta;
pub const fight_stage_meta = fight_stage_mod.meta;
pub const fight_camera_meta = fight_camera_mod.meta;
pub const active_ragdoll_meta = active_ragdoll_mod.meta;
pub const grab_meta = grab_mod.meta;
pub const breakable_meta = breakable_mod.meta;
pub const rope_meta = rope_mod.meta;
pub const impact_sound_meta = impact_sound_mod.meta;
pub const floating_origin_meta = floating_origin_mod.meta;
/// Many units as rows outside the ECS (docs/SCALE.md).
pub const Crowd = crowd_mod.Crowd;
pub const crowd_meta = crowd_mod.meta;
pub const CrowdWaves = crowd_waves_mod.CrowdWaves;
pub const crowd_waves_meta = crowd_waves_mod.meta;
pub const replicated_meta = replicated_mod.meta;
pub const levels_meta = levels_mod.meta;
pub const level_select_meta = level_select_mod.meta;
pub const setting_meta = setting_mod.meta;
pub const credits_meta = credits_list_mod.meta;
pub const bone_attachment_meta = bone_attachment_mod.meta;
pub const cloth_meta = cloth_mod.meta;
pub const cloth_collider_meta = cloth_collider_mod.meta;
pub const animation_layers_meta = animation_layers_mod.meta;
pub const animation_states_meta = animation_states_mod.meta;
pub const terrain_materials_meta = terrain_materials_mod.meta;
pub const terrain_scatter_meta = terrain_scatter_mod.meta;
pub const limb_ik_meta = limb_ik_mod.meta;
pub const input_context_meta = input_context_mod.meta;
pub const settings_page_meta = settings_page_mod.meta;
pub const team_meta = team_mod.meta;
pub const room_meta = room_mod.meta;
pub const surface_wear_meta = surface_wear_mod.meta;
pub const list_meta = ui_list_mod.meta;
pub const show_when_meta = show_when_mod.meta;
pub const text_field_meta = text_field_mod.meta;
pub const slider_meta = slider_mod.meta;
pub const toggle_meta = toggle_mod.meta;
pub const tabs_meta = tabs_mod.meta;
pub const dropdown_meta = dropdown_mod.meta;
pub const tooltip_meta = tooltip_mod.meta;
pub const context_menu_meta = context_menu_mod.meta;
pub const draggable_meta = draggable_mod.meta;
pub const drop_slot_meta = drop_slot_mod.meta;
pub const window_meta = window_mod.meta;
pub const motion_meta = motion_mod.meta;
pub const model_view_meta = model_view_mod.meta;
pub const nav_agent_meta = nav_agent_mod.meta;
pub const nav_area_meta = nav_area_mod.meta;
pub const nav_link_meta = nav_link_mod.meta;
pub const nav_mesh_meta = nav_mesh_mod.meta;
pub const timeline_meta = timeline_mod.meta;
pub const talk_meta = talk_mod.meta;
pub const quests_meta = quests_mod.meta;
pub const ragdoll_meta = ragdoll_mod.meta;
pub const posed_bones_meta = posed_bones_mod.meta;
pub const effect_meta = effect_mod.meta;
pub const blend_shapes_meta = blend_shapes_mod.meta;

/// How many of `builtin_metas` zigame 1.0.0 had: the first ones. No project has
/// a component of its own by one of those names, and one may have any that came
/// after, from before it came (`native.zig`, "The game was there first").
pub const first_release_count: usize = 94;

/// Every built-in meta, in registration (and scene file) order: a new one goes
/// at the end.
pub const builtin_metas = [_]ComponentMeta{
    transform_meta,
    mesh_renderer_meta,
    camera_meta,
    light_meta,
    tag_meta,
    script_meta,
    spinner_meta,
    rigid_body_meta,
    collider_meta,
    audio_source_meta,
    audio_listener_meta,
    label_meta,
    character_body_meta,
    material_meta,
    animator_meta,
    particle_emitter_meta,
    sprite_meta,
    tilemap_meta,
    post_process_meta,
    variables_meta,
    timer_meta,
    lifetime_meta,
    trigger_meta,
    collectible_meta,
    mover_meta,
    follow_camera_meta,
    health_meta,
    damage_meta,
    hitbox_meta,
    spawner_meta,
    projectile_meta,
    shooter_meta,
    checkpoint_meta,
    respawn_meta,
    door_meta,
    switch_meta,
    scene_loader_meta,
    sprite_animator_meta,
    music_meta,
    player_controller_meta,
    persist_meta,
    save_trigger_meta,
    panel_meta,
    bar_meta,
    image_meta,
    button_meta,
    text_meta,
    screen_meta,
    screens_meta,
    save_slots_meta,
    prefab_meta,
    environment_meta,
    sub_scenes_meta,
    joint_meta,
    buoyancy_meta,
    vehicle_meta,
    reverb_zone_meta,
    audio_occlusion_meta,
    blend_tree_meta,
    foot_ik_meta,
    morph_meta,
    lod_meta,
    decal_meta,
    light2d_meta,
    sprite_lighting_meta,
    terrain_meta,
    water_meta,
    reflection_probe_meta,
    occluder_meta,
    planet_meta,
    terrain_volume_meta,
    outline_meta,
    face_shading_meta,
    hit_flash_meta,
    player_slot_meta,
    fighter_meta,
    fight_stage_meta,
    fight_camera_meta,
    active_ragdoll_meta,
    grab_meta,
    breakable_meta,
    rope_meta,
    impact_sound_meta,
    floating_origin_meta,
    crowd_meta,
    crowd_waves_meta,
    replicated_meta,
    levels_meta,
    level_select_meta,
    setting_meta,
    credits_meta,
    bone_attachment_meta,
    cloth_meta,
    cloth_collider_meta,
    animation_layers_meta,
    animation_states_meta,
    terrain_materials_meta,
    terrain_scatter_meta,
    limb_ik_meta,
    input_context_meta,
    settings_page_meta,
    fog_volume_meta,
    weather_meta,
    night_light_meta,
    clouds_meta,
    team_meta,
    room_meta,
    surface_wear_meta,
    list_meta,
    show_when_meta,
    text_field_meta,
    slider_meta,
    toggle_meta,
    tabs_meta,
    dropdown_meta,
    tooltip_meta,
    context_menu_meta,
    draggable_meta,
    drop_slot_meta,
    window_meta,
    motion_meta,
    model_view_meta,
    nav_agent_meta,
    nav_area_meta,
    nav_link_meta,
    nav_mesh_meta,
    timeline_meta,
    talk_meta,
    quests_meta,
    ragdoll_meta,
    posed_bones_meta,
    effect_meta,
    blend_shapes_meta,
    fur_meta,
    model_scatter_meta,
};

// ─── Registry initialization ────────────────────────────────────────────────

const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;

/// Register all built-in components with the given registry.
pub fn registerBuiltins(registry: *ComponentRegistry) !void {
    for (builtin_metas) |meta| try registry.register(meta);
}

test {
    _ = @import("components_tests.zig");
    _ = @import("fighter_tests.zig");
    _ = @import("spinner_tests.zig");
    _ = @import("audio_components_tests.zig");
    _ = @import("label_tests.zig");
    _ = @import("character_body_tests.zig");
    _ = @import("material_tests.zig");
    _ = @import("animator_tests.zig");
    _ = @import("particle_emitter_tests.zig");
    _ = @import("sprite_tests.zig");
    _ = @import("tilemap_tests.zig");
    _ = @import("post_process_tests.zig");
    _ = @import("variables_tests.zig");
    _ = @import("event_bus_tests.zig");
    _ = @import("reactions_tests.zig");
    _ = @import("timer_tests.zig");
    _ = @import("lifetime_tests.zig");
    _ = @import("trigger_tests.zig");
    _ = @import("collectible_tests.zig");
    _ = @import("behaviours_tests.zig");
    _ = @import("volume.zig");
    _ = @import("clone.zig");
    _ = @import("mover_tests.zig");
    _ = @import("follow_camera_tests.zig");
    _ = @import("health_tests.zig");
    _ = @import("hitbox_tests.zig");
    _ = @import("spawner_tests.zig");
    _ = @import("spawner_layout.zig");
    _ = @import("projectile_tests.zig");
    _ = @import("shooter_tests.zig");
    _ = @import("checkpoint_tests.zig");
    _ = @import("respawn_tests.zig");
    _ = @import("door_tests.zig");
    _ = @import("switch_tests.zig");
    _ = @import("scene_loader_tests.zig");
    _ = @import("sprite_animator_tests.zig");
    _ = @import("music_tests.zig");
    _ = @import("player_controller_tests.zig");
    _ = @import("save_trigger_tests.zig");
    _ = @import("persist.zig");
    _ = @import("ui_common.zig");
    _ = @import("ui_widget_tests.zig");
    _ = @import("save_slots_tests.zig");
    _ = @import("prefab.zig");
    _ = @import("sub_scenes.zig");
    _ = @import("docs_tests.zig");
    _ = @import("environment.zig");
    _ = @import("joint.zig");
    _ = @import("joint_tests.zig");
    _ = @import("buoyancy.zig");
    _ = @import("vehicle.zig");
    _ = @import("vehicle_tests.zig");
    _ = @import("reverb_zone.zig");
    _ = @import("audio_occlusion.zig");
    _ = @import("blend_tree_tests.zig");
    _ = @import("foot_ik_tests.zig");
    _ = @import("morph_tests.zig");
    _ = @import("lod_tests.zig");
    _ = @import("decal_tests.zig");
    _ = @import("light2d_tests.zig");
    _ = @import("terrain_water_tests.zig");
    _ = @import("terrain_materials.zig");
    _ = @import("procgen_components_tests.zig");
    // Phase 22: the presentation tick, and the stylized components as data.
    _ = @import("presentation.zig");
    _ = @import("stylized_components_tests.zig");
    _ = @import("active_ragdoll.zig");
    _ = @import("grab.zig");
    _ = @import("breakable.zig");
    _ = @import("rope.zig");
    _ = @import("impact_sound.zig");
    _ = @import("physics_kit_tests.zig");
    // Phase 27 part 2: the floating origin as data.
    _ = @import("floating_origin.zig");
    _ = @import("crowd_tests.zig");
    _ = @import("crowd_waves.zig");
    _ = @import("replicated.zig");
    _ = @import("replicated_tests.zig");
    _ = @import("fog_volume_tests.zig");
    _ = @import("levels.zig");
    _ = @import("level_select.zig");
    _ = @import("setting.zig");
    _ = @import("credits_list.zig");
    _ = @import("bone_attachment.zig");
    _ = @import("cloth.zig");
    _ = @import("cloth_collider.zig");
    _ = @import("animation_layers.zig");
    _ = @import("animation_states.zig");
    _ = @import("limb_ik.zig");
    _ = @import("input_context.zig");
    _ = @import("settings_page.zig");
    _ = @import("team.zig");
    _ = @import("room.zig");
    _ = @import("surface_wear.zig");
    _ = @import("fur_tests.zig");
    _ = @import("model_scatter_tests.zig");
    _ = @import("ui_list.zig");
    _ = @import("show_when.zig");
    _ = @import("text_field.zig");
    _ = @import("slider.zig");
    _ = @import("toggle.zig");
    _ = @import("tabs.zig");
    _ = @import("dropdown.zig");
    _ = @import("tooltip.zig");
    _ = @import("context_menu.zig");
    _ = @import("draggable.zig");
    _ = @import("drop_slot.zig");
    _ = @import("window.zig");
    _ = @import("motion.zig");
    _ = @import("model_view.zig");
    _ = @import("nav_agent.zig");
    _ = @import("nav_area.zig");
    _ = @import("nav_link.zig");
    _ = @import("nav_mesh.zig");
    _ = @import("timeline.zig");
    _ = @import("talk.zig");
    _ = @import("quests.zig");
    _ = @import("ragdoll.zig");
    _ = @import("posed_bones.zig");
    _ = @import("effect.zig");
    _ = @import("blend_shapes.zig");
}
