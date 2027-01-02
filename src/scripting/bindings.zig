//! The Lua API, generated from the Component Registry.
//!
//! Nothing here names a component type: `self:get("Transform")` walks
//! `ComponentMeta.fields` through `ecs/field_access.zig`, exactly like the scene
//! serializer does for JSON, so a new built-in component is
//! scriptable the moment it is registered — no `switch`, no per-component code.
//!
//! Value conventions (the same ones the scene files use, in Lua shapes):
//! `float`/`int` → number, `bool` → boolean, `string` → string, `enum` → the
//! variant name, `entity` → an entity handle (nil when unset), and vectors →
//! `{ x =, y =, z = (, w =) }` which also carry `[1..n]` (and `r,g,b,a` for
//! colors). Writes accept any of those spellings and leave the lanes a table
//! omits untouched.
//!
//! Every function reaches its `ScriptRuntime` through the Lua state's extra
//! space (`ScriptRuntime.fromState`), which Lua copies into each coroutine, so
//! the same bindings work on the main state and inside `zigame.spawn`.
const std = @import("std");
const zlua = @import("zlua");
const zm = @import("zmath");
const core = @import("../core.zig");
const physics_mod = @import("../physics/physics.zig");
const runtime_mod = @import("runtime.zig");
const action_calls = @import("action_calls.zig");
const cue_calls = @import("cue_calls.zig");

const Lua = zlua.Lua;
const ScriptRuntime = runtime_mod.ScriptRuntime;
const Instance = runtime_mod.Instance;
const Entity = core.ecs.Entity;
const null_entity = core.ecs.null_entity;
const ComponentMeta = core.ecs.ComponentMeta;
const FieldDescriptor = core.ecs.FieldDescriptor;
const field_access = core.ecs.field_access;
const PhysicsWorld = runtime_mod.PhysicsWorld;
const AudioEngine = runtime_mod.AudioEngine;
const CollisionEvent = runtime_mod.CollisionEvent;
const variables_mod = core.components.variables_mod;
const game_events = core.components.event_bus;
const script_fields = @import("script_fields.zig");
const haptics = @import("../runtime/haptics.zig");
const action_map = @import("../runtime/action_map.zig");
const procgen_edits = @import("../procgen/edits.zig");
const terrain_gen = @import("../procgen/terrain.zig");
const height_map = @import("../terrain/height_map.zig");
const log = @import("../util/log.zig").scoped(.script);
const limits = @import("limits.zig");
const old_lua = @import("old_lua.zig");
const old_name = @import("../ecs/old_name.zig");
const save_loaded = @import("save_loaded.zig");
const player_bindings = @import("player_bindings.zig");
const pad_bindings = @import("pad_bindings.zig");
const subtitle_bindings = @import("subtitle_bindings.zig");
const row_tables = @import("row_tables.zig");
const ui_bindings = @import("ui_bindings.zig");

/// Standard-library names copied into the shared base environment. Everything
/// left out is out on purpose: `load`/`loadstring`/`dofile`/`loadfile` (a script
/// must not compile bytecode), `require`, `collectgarbage`, `_G` (no shared
/// mutable globals between scripts) — and `io`, `os`, `package` and `debug` are
/// never opened at all.
const safe_globals = [_][:0]const u8{
    "assert",       "error",    "getmetatable", "ipairs", "next",   "pairs",
    "pcall",        "rawequal", "rawget",       "rawlen", "rawset", "select",
    "setmetatable", "tonumber", "tostring",     "type",   "xpcall", "_VERSION",
    "coroutine",    "math",     "string",       "table",  "utf8",
};

/// Named lanes of a vector-like field, in order.
const axis_keys = [_][:0]const u8{ "x", "y", "z", "w" };
/// Extra aliases a `color` field also answers to.
const color_keys = [_][:0]const u8{ "r", "g", "b", "a" };

// ─── Installation ───────────────────────────────────────────────────────────

/// Open the allowed libraries and build the shared tables: the read-only base
/// environment every script's `_ENV` inherits from, the `zigame` API, the
/// entity-handle metatable and the cancel-handle metatable.
pub fn install(self: *ScriptRuntime) error{OutOfMemory}!void {
    const lua = self.lua;
    lua.openBase();
    lua.openTable();
    lua.openString();
    lua.openMath();
    lua.openCoroutine();
    lua.openUtf8();
    // Before anything copies them: the two functions that loop in C are bounded.
    if (!limits.installBounds(lua)) log.warn("string.rep and table.move could not be bounded", .{});

    const top = lua.getTop();
    defer lua.setTop(top);

    lua.newTable();
    const base = lua.getTop();
    lua.pushGlobalTable();
    const globals = lua.getTop();
    inline for (safe_globals) |name| {
        _ = lua.getField(globals, name);
        lua.setField(base, name);
    }
    lua.setTop(base);

    // `print` goes to the engine log, never to stdout.
    lua.pushFunction(zlua.wrap(luaLog));
    lua.setField(base, "print");
    pushZigameTable(self);
    lua.setField(base, "zigame");

    lua.pushValue(base);
    self.base_ref = self.takeRef();

    // Instance environments share this metatable: reads fall through to the
    // base table, writes stay in the instance's own environment.
    lua.newTable();
    lua.pushValue(base);
    lua.setField(-2, "__index");
    self.env_meta_ref = self.takeRef();

    installEntityMeta(self);
    installHandleMeta(self);
    lua.newTable();
    self.modules_ref = self.takeRef();
    old_lua.install(self);
    seedRandom(self);
}

/// Seed `math.random` from the project's seed. Lua 5.4 seeds itself from the
/// clock and the address of a heap object when `randomseed` is never called, so
/// without this every run of the same replay would draw different numbers and
/// no state digest would ever match (docs/TESTING.md -> "Determinism").
fn seedRandom(self: *ScriptRuntime) void {
    const lua = self.lua;
    const top = lua.getTop();
    defer lua.setTop(top);
    if (lua.getGlobal("math") != .table) return;
    if (lua.getField(-1, "randomseed") != .function) return;
    lua.pushInteger(@bitCast(self.options.seed));
    lua.pushInteger(0);
    lua.protectedCall(.{ .args = 2, .results = 0 }) catch {
        log.warn("math.random could not be seeded; scripted randomness will not be reproducible", .{});
    };
}

fn installEntityMeta(self: *ScriptRuntime) void {
    const lua = self.lua;
    lua.newTable();
    setFn(lua, "has", entityHas);
    setFn(lua, "get", entityGet);
    setFn(lua, "set", entitySet);
    setFn(lua, "add", entityAdd);
    setFn(lua, "remove", entityRemove);
    setFn(lua, "parent", entityParent);
    setFn(lua, "set_parent", entitySetParent);
    setFn(lua, "children", entityChildren);
    setFn(lua, "find_child", entityFindChild);
    setFn(lua, "world_position", entityWorldPosition);
    setFn(lua, "world_rotation", entityWorldRotation);
    setFn(lua, "destroy_tree", entityDestroyTree);
    setFn(lua, "position", entityPosition);
    setFn(lua, "set_position", entitySetPosition);
    setFn(lua, "rotation", entityRotation);
    setFn(lua, "set_rotation", entitySetRotation);
    setFn(lua, "scale", entityScale);
    setFn(lua, "set_scale", entitySetScale);
    lua.pushValue(-1);
    self.entity_methods_ref = self.takeRef();

    lua.newTable();
    lua.pushFunction(zlua.wrap(entityIndex));
    lua.setField(-2, "__index");
    lua.pushFunction(zlua.wrap(entityEquals));
    lua.setField(-2, "__eq");
    lua.pushFunction(zlua.wrap(entityToString));
    lua.setField(-2, "__tostring");
    lua.pushBoolean(false);
    lua.setField(-2, "__metatable");
    self.entity_meta_ref = self.takeRef();
    lua.pop(1);
}

fn installHandleMeta(self: *ScriptRuntime) void {
    const lua = self.lua;
    lua.newTable();
    lua.newTable();
    setFn(lua, "cancel", luaCancel);
    lua.setField(-2, "__index");
    lua.pushBoolean(false);
    lua.setField(-2, "__metatable");
    self.handle_meta_ref = self.takeRef();
}

fn pushZigameTable(self: *ScriptRuntime) void {
    const lua = self.lua;
    lua.newTable();
    setFn(lua, "log", luaLog);
    setFn(lua, "after", luaAfter);
    setFn(lua, "every", luaEvery);
    setFn(lua, "cancel", luaCancel);
    setFn(lua, "spawn", luaSpawn);
    setFn(lua, "wait", luaWait);
    setFn(lua, "emit", luaEmit);
    setFn(lua, "on", luaOn);
    setFn(lua, "fields", luaFields);
    setFn(lua, "require", luaRequire);
    setFn(lua, "cue", cue_calls.luaCue);

    lua.newTable();
    setFn(lua, "find", luaWorldFind);
    setFn(lua, "get", luaWorldGet);
    setFn(lua, "find_by_tag", luaWorldFindByTag);
    setFn(lua, "find_with", luaWorldFindWith);
    setFn(lua, "find_in_radius", luaWorldFindInRadius);
    setFn(lua, "spawn", luaWorldSpawn);
    setFn(lua, "spawn_prefab", luaWorldSpawnPrefab);
    setFn(lua, "destroy", luaWorldDestroy);
    setFn(lua, "entities", luaWorldEntities);
    setFn(lua, "get_many", luaWorldGetMany);
    setFn(lua, "set_many", luaWorldSetMany);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "world");

    // `zigame.save.*` — the saved game (docs/PROJECT_FORMAT.md -> "Saves").
    lua.newTable();
    setFn(lua, "write", luaSaveWrite);
    setFn(lua, "read", luaSaveRead);
    setFn(lua, "delete", luaSaveDelete);
    setFn(lua, "list", luaSaveList);
    setFn(lua, "on_load", luaSaveOnLoad);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "save");

    // `zigame.ui.*` — the screens (docs/UI.md -> "Screens").
    lua.newTable();
    setFn(lua, "show", luaUiShow);
    setFn(lua, "hide", luaUiHide);
    setFn(lua, "toggle", luaUiToggle);
    setFn(lua, "shown", luaUiShown);
    setFn(lua, "focus", luaUiFocus);
    setFn(lua, "set_text", luaUiSetText);
    setFn(lua, "get_text", luaUiGetText);
    setFn(lua, "set_visible", luaUiSetVisible);
    setFn(lua, "set_image", luaUiSetImage);
    setFn(lua, "set_bar", luaUiSetBar);
    setFn(lua, "set_focus", luaUiSetFocus);
    setFn(lua, "fade", luaUiFade);
    ui_bindings.install(lua);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "ui");

    // `zigame.scene.*` — several scenes at once (docs/SCRIPTING.md).
    lua.newTable();
    setFn(lua, "load", luaSceneLoad);
    setFn(lua, "unload", luaSceneUnload);
    setFn(lua, "loaded", luaSceneLoaded);
    setFn(lua, "set_persistent", luaSceneSetPersistent);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "scene");

    // `zigame.time.*` — simulated clock, tick counter, and time scale.
    lua.newTable();
    setFn(lua, "elapsed", luaTimeElapsed);
    setFn(lua, "tick", luaTimeTick);
    setFn(lua, "scale", luaTimeScale);
    setFn(lua, "set_scale", luaTimeSetScale);
    setFn(lua, "paused", luaTimePaused);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "time");

    // `zigame.app.*` — host lifecycle.
    lua.newTable();
    setFn(lua, "quit", luaAppQuit);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "app");

    // `zigame.levels.*` — the game's levels and the player's progress
    // (docs/PROJECT_FORMAT.md -> "Levels and progression").
    lua.newTable();
    setFn(lua, "start", luaLevelsStart);
    setFn(lua, "complete", luaLevelsComplete);
    setFn(lua, "leave", luaLevelsLeave);
    setFn(lua, "current", luaLevelsCurrent);
    setFn(lua, "list", luaLevelsList);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "levels");

    lua.newTable();
    setFn(lua, "action", luaInputAction);
    setFn(lua, "down", luaInputDown);
    setFn(lua, "pressed", luaInputPressed);
    setFn(lua, "released", luaInputReleased);
    setFn(lua, "axis", luaInputAxis);
    setFn(lua, "mouse_pos", luaInputMousePos);
    setFn(lua, "mouse_delta", luaInputMouseDelta);
    setFn(lua, "mouse_wheel", luaInputMouseWheel);
    setFn(lua, "local_players", luaInputLocalPlayers);
    setFn(lua, "controllers", luaInputControllers);
    setFn(lua, "device", player_bindings.device);
    setFn(lua, "move_controller", luaInputMoveController);
    setFn(lua, "seats", luaInputSeats);
    setFn(lua, "joining", luaInputJoining);
    setFn(lua, "join", luaInputJoin);
    setFn(lua, "leave", luaInputLeave);
    setFn(lua, "set_cursor_locked", luaInputSetCursorLocked);
    setFn(lua, "set_cursor_visible", luaInputSetCursorVisible);
    setFn(lua, "rumble", luaInputRumble);
    inline for (context_functions) |entry| setPlayerFn(lua, entry[0], entry[1], 1);
    // Slot 0: whoever plays at this machine, a match's player among them.
    inline for (pad_bindings.functions) |entry| setPlayerFn(lua, entry[0], entry[1], 0);
    installPlayerTables(self);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "input");

    // `zigame.player.*` — a player's own controls and options.
    player_bindings.push(lua);
    lua.setField(-2, "player");

    // The physics calls a platformer needs: push a body, drive a character,
    // ask what it is standing on and what it is touching. Everything else about
    // a body is component data, so it already works through
    // `self:get("RigidBody")`.
    lua.newTable();
    setFn(lua, "apply_force", luaPhysicsApplyForce);
    setFn(lua, "apply_force_at_point", luaPhysicsApplyForceAtPoint);
    setFn(lua, "apply_impulse", luaPhysicsApplyImpulse);
    setFn(lua, "apply_impulse_at_point", luaPhysicsApplyImpulseAtPoint);
    setFn(lua, "apply_torque", luaPhysicsApplyTorque);
    setFn(lua, "apply_angular_impulse", luaPhysicsApplyAngularImpulse);
    setFn(lua, "set_velocity", luaPhysicsSetVelocity);
    setFn(lua, "get_velocity", luaPhysicsGetVelocity);
    setFn(lua, "velocity", luaPhysicsGetVelocity);
    setFn(lua, "set_angular_velocity", luaPhysicsSetAngularVelocity);
    setFn(lua, "get_angular_velocity", luaPhysicsGetAngularVelocity);
    setFn(lua, "angular_velocity", luaPhysicsGetAngularVelocity);
    setFn(lua, "gravity", luaPhysicsGetGravity);
    setFn(lua, "set_gravity", luaPhysicsSetGravity);
    setFn(lua, "teleport", luaPhysicsTeleport);
    setFn(lua, "raycast", luaPhysicsRaycast);
    setFn(lua, "raycast_all", luaPhysicsRaycastAll);
    setFn(lua, "sphere_cast", luaPhysicsSphereCast);
    setFn(lua, "overlap_sphere", luaPhysicsOverlapSphere);
    setFn(lua, "overlap_box", luaPhysicsOverlapBox);
    setFn(lua, "move", luaPhysicsMove);
    setFn(lua, "jump", luaPhysicsJump);
    setFn(lua, "is_grounded", luaPhysicsIsGrounded);
    setFn(lua, "crouch", luaPhysicsCrouch);
    setFn(lua, "is_crouched", luaPhysicsIsCrouched);
    setFn(lua, "ground", luaPhysicsGround);
    setFn(lua, "wall", luaPhysicsWall);
    setFn(lua, "overlaps", luaPhysicsOverlaps);
    setFn(lua, "break_now", luaPhysicsBreakNow);
    // The runtime numbers a Joint and a Vehicle carry after each step (never
    // saved, so `self:get` cannot see them): a door's angle, a speedometer.
    setFn(lua, "joint", luaPhysicsJoint);
    setFn(lua, "vehicle", luaPhysicsVehicle);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "physics");

    // `zigame.planet.*` — the procedural worlds (docs/PROCGEN.md): dig, fill
    // or smooth a sphere/box at a world point, and read density, biome, normal, ground.
    lua.newTable();
    setFn(lua, "dig", luaPlanetDig);
    setFn(lua, "fill", luaPlanetFill);
    setFn(lua, "smooth", luaPlanetSmooth);
    setFn(lua, "dig_box", luaPlanetDigBox);
    setFn(lua, "fill_box", luaPlanetFillBox);
    setFn(lua, "density", luaPlanetDensity);
    setFn(lua, "biome", luaPlanetBiome);
    setFn(lua, "normal", luaPlanetNormal);
    setFn(lua, "ground", luaPlanetGround);
    setFn(lua, "up", luaPlanetUp);
    setFn(lua, "structures", luaPlanetStructures);
    setFn(lua, "nearest_structure", luaPlanetNearestStructure);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "planet");

    // `zigame.terrain.*` — height and surface normal queries on standard `Terrain` heightfields.
    lua.newTable();
    setFn(lua, "height", luaTerrainHeight);
    setFn(lua, "normal", luaTerrainNormal);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "terrain");

    lua.newTable();
    @import("water_bindings.zig").install(lua);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "water");
    // An active ragdoll's pose and dials (docs/PHYSICS.md -> "Active
    // ragdolls"): the pose is runtime state a script writes by part name,
    // which `self:set` cannot reach; the dials are the component's fields,
    // here for the one-liners a game writes.
    lua.newTable();
    setFn(lua, "set_pose", luaRagdollSetPose);
    setFn(lua, "strength", luaRagdollStrength);
    setFn(lua, "balance", luaRagdollBalance);
    setFn(lua, "limp", luaRagdollLimp);
    setFn(lua, "state", luaRagdollState);
    setFn(lua, "held", luaRagdollHeld);
    // A skinned character that falls and gets up (docs/PHYSICS.md -> "A
    // character that falls"), found from what carries it.
    setFn(lua, "fall", luaRagdollFall);
    setFn(lua, "push", luaRagdollPush);
    setFn(lua, "get_up", luaRagdollGetUp);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "ragdoll");

    // Four audio calls, for the same reason: a fire-and-forget sound, the same
    // thing placed in the world, the panic button, and the mixer sliders.
    // Anything attached to an entity is component data and already reachable
    // through `self:set("AudioSource", …)`.
    lua.newTable();
    setFn(lua, "play", luaAudioPlay);
    setFn(lua, "play_at", luaAudioPlayAt);
    setFn(lua, "stop", luaAudioStop);
    setFn(lua, "set_paused", luaAudioSetPaused);
    setFn(lua, "set_volume", luaAudioSetVolume);
    setFn(lua, "set_pitch", luaAudioSetPitch);
    setFn(lua, "set_position", luaAudioSetPosition);
    setFn(lua, "is_playing", luaAudioIsPlaying);
    setFn(lua, "stop_all", luaAudioStopAll);
    setFn(lua, "set_bus_volume", luaAudioSetBusVolume);
    setFn(lua, "get_bus_volume", luaAudioGetBusVolume);
    setFn(lua, "set_bus_paused", luaAudioSetBusPaused);
    setFn(lua, "is_bus_paused", luaAudioIsBusPaused);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "audio");

    // `zigame.subtitles.*` — words that belong to no recording.
    lua.newTable();
    inline for (subtitle_bindings.functions) |entry| setFn(lua, entry[0], entry[1]);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "subtitles");

    // The game's own numbers (docs/PROJECT_FORMAT.md -> `Variables`). Three
    // calls, because a variable is not component data on the entity a script
    // runs on: it is one table the whole scene shares.
    lua.newTable();
    setFn(lua, "get", luaVarsGet);
    setFn(lua, "set", luaVarsSet);
    setFn(lua, "add", luaVarsAdd);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "vars");

    lua.newTable();
    setFn(lua, "burst", luaParticlesBurst);
    setFn(lua, "burst_at", luaParticlesBurstAt);
    setFn(lua, "clear", luaParticlesClear);
    setFn(lua, "count", luaParticlesCount);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "particles");

    // Effects by name (docs/EFFECTS.md): `effects_lua.zig`.
    @import("effects_lua.zig").pushTable(lua);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "effects");

    // The crowd (docs/SCALE.md): its settings are the `Crowd` component, its
    // units are rows a script reaches through these — what a turret, an
    // explosion and a wave counter ask.
    lua.newTable();
    setFn(lua, "count", luaCrowdCount);
    setFn(lua, "spawn", luaCrowdSpawn);
    setFn(lua, "in_radius", luaCrowdInRadius);
    setFn(lua, "in_cone", luaCrowdInCone);
    setFn(lua, "count_in", luaCrowdCountIn);
    setFn(lua, "raycast", luaCrowdRaycast);
    setFn(lua, "damage", luaCrowdDamage);
    setFn(lua, "damage_unit", luaCrowdDamageUnit);
    setFn(lua, "kill", luaCrowdKill);
    setFn(lua, "clear", luaCrowdClear);
    setFn(lua, "set_target", luaCrowdSetTarget);
    setFn(lua, "flow_at", luaCrowdFlowAt);
    setFn(lua, "unit", luaCrowdUnit);
    setFn(lua, "nearest", luaCrowdNearest);
    setFn(lua, "stats", luaCrowdStats);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "crowd");

    // The same query works offline, including in a browser.
    lua.newTable();
    setFn(lua, "player", luaSteamPlayer);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "steam");

    // Live multiplayer session queries, custom messages/RPCs, and in-game host/join/leave.
    lua.newTable();
    setFn(lua, "is_networked", luaNetIsNetworked);
    setFn(lua, "is_host", luaNetIsHost);
    setFn(lua, "role", luaNetRole);
    setFn(lua, "model", luaNetModel);
    setFn(lua, "state", luaNetState);
    setFn(lua, "note", luaNetNote);
    setFn(lua, "local_slot", luaNetLocalSlot);
    setFn(lua, "peer_count", luaNetPeerCount);
    setFn(lua, "rtt", luaNetRtt);
    setFn(lua, "players", luaNetPlayers);
    setFn(lua, "send", luaNetSend);
    setFn(lua, "broadcast", luaNetBroadcast);
    setFn(lua, "host", luaNetHost);
    setFn(lua, "join", luaNetJoin);
    setFn(lua, "leave", luaNetLeave);
    setFn(lua, "act", action_calls.luaAct);
    setFn(lua, "on_action", action_calls.luaOnAction);
    setFn(lua, "tick", action_calls.luaTick);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "net");

    // Fighting kit inspection, scripted AI input overrides, and rematch (docs/FIGHTING.md).
    lua.newTable();
    setFn(lua, "state", luaFightState);
    setFn(lua, "stage", luaFightStage);
    setFn(lua, "projectiles", luaFightProjectiles);
    setFn(lua, "set_input", luaFightSetInput);
    setFn(lua, "rematch", luaFightRematch);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "fight");

    // Camera projection, picking rays, viewport size, and shake (docs/RENDERING.md).
    lua.newTable();
    setFn(lua, "world_to_screen", luaCameraWorldToScreen);
    setFn(lua, "screen_to_ray", luaCameraScreenToRay);
    setFn(lua, "viewport_size", luaCameraViewportSize);
    setFn(lua, "shake", luaCameraShake);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "camera");

    // Skeletal animation queries and bone world transforms (docs/RENDERING.md).
    lua.newTable();
    setFn(lua, "duration", luaAnimationDuration);
    setFn(lua, "clips", luaAnimationClips);
    setFn(lua, "bones", luaAnimationBones);
    setFn(lua, "is_finished", luaAnimationIsFinished);
    setFn(lua, "bone_transform", luaAnimationBoneTransform);
    setFn(lua, "layer", luaAnimationLayer);
    setFn(lua, "set_layer", luaAnimationSetLayer);
    setFn(lua, "set_param", luaAnimationSetParam);
    setFn(lua, "fire", luaAnimationFire);
    setFn(lua, "param", luaAnimationParam);
    setFn(lua, "state", luaAnimationState);
    // Limb IK: reach, find, plant, release, look (docs/RENDERING.md → "Limb IK").
    setFn(lua, "reach", luaAnimationReach);
    setFn(lua, "find", luaAnimationFind);
    setFn(lua, "plant", luaAnimationPlant);
    setFn(lua, "release", luaAnimationRelease);
    setFn(lua, "set_limb", luaAnimationSetLimb);
    setFn(lua, "look_at", luaAnimationLookAt);
    setFn(lua, "limb", luaAnimationLimb);
    // Bones turned by hand (docs/RENDERING.md → "Bones turned by hand").
    setFn(lua, "turn_bone", luaAnimationTurnBone);
    setFn(lua, "release_bone", luaAnimationReleaseBone);
    setFn(lua, "match_limb", luaAnimationMatchLimb);
    @import("shape_bindings.zig").install(lua);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "animation");

    lua.newTable();
    @import("fur_bindings.zig").install(lua);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "fur");

    lua.newTable();
    @import("photo_bindings.zig").install(lua);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "photo");

    // Tilemap cell queries and runtime edits (docs/RENDERING.md).
    lua.newTable();
    setFn(lua, "get", luaTilemapGet);
    setFn(lua, "set", luaTilemapSet);
    setFn(lua, "world_to_cell", luaTilemapWorldToCell);
    setFn(lua, "cell_to_world", luaTilemapCellToWorld);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "tilemap");

    // Navigation: a grid's A* (docs/SCRIPTING.md), and the level's own ground
    // and who walks on it (docs/NAVIGATION.md).
    lua.newTable();
    setFn(lua, "find_path", luaNavFindPath);
    @import("nav_bindings.zig").install(lua);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "nav");

    // Real-time XPBD cloth simulation (docs/CLOTH.md).
    lua.newTable();
    setFn(lua, "stats", luaClothStats);
    setFn(lua, "set_wind", luaClothSetWind);
    setFn(lua, "impulse", luaClothImpulse);
    setFn(lua, "grab", luaClothGrab);
    setFn(lua, "pin", luaClothPin);
    setFn(lua, "unpin", luaClothUnpin);
    setFn(lua, "reset", luaClothReset);
    setFn(lua, "particle", luaClothParticle);
    pushReadOnlyProxy(lua);
    lua.setField(-2, "cloth");

    // `zigame.timeline.*` (docs/SCRIPTING.md -> "Stories").
    @import("story_bindings.zig").install(lua);

    pushReadOnlyProxy(lua);
}

/// Replace the table on top of the stack with a proxy that reads through to it
/// and refuses writes, so one script cannot reshape the API for the others.
pub fn pushReadOnlyProxy(lua: *Lua) void {
    lua.newTable();
    lua.newTable();
    lua.pushValue(-3);
    lua.setField(-2, "__index");
    lua.pushFunction(zlua.wrap(readOnlyError));
    lua.setField(-2, "__newindex");
    lua.pushBoolean(false);
    lua.setField(-2, "__metatable");
    lua.setMetatable(-2);
    lua.remove(-2);
}

pub fn setFn(lua: *Lua, name: [:0]const u8, comptime function: anytype) void {
    lua.pushFunction(zlua.wrap(function));
    lua.setField(-2, name);
}

/// Create the per-instance `self` table (`id`, `state`, the entity metatable).
/// It survives reloads, and with it everything the script kept in `self.state`.
pub fn createSelfTable(self: *ScriptRuntime, instance: *Instance) void {
    const lua = self.lua;
    lua.createTable(0, 3);
    lua.pushInteger(@intCast(instance.entity));
    lua.setField(-2, "id");
    lua.newTable();
    lua.setField(-2, "state");
    self.pushRef(self.entity_meta_ref);
    lua.setMetatable(-2);
    instance.self_ref = self.takeRef();
}

/// Push a fresh environment for `instance` and record it as its `env_ref`. The
/// table is left on the stack for the caller to install as the chunk's `_ENV`.
pub fn pushInstanceEnv(self: *ScriptRuntime, instance: *Instance) void {
    const lua = self.lua;
    lua.newTable();
    self.pushRef(self.env_meta_ref);
    lua.setMetatable(-2);
    lua.pushValue(-1);
    instance.env_ref = self.takeRef();
}

/// `protectedCall`'s message handler: turn the error object into a string and
/// append the Lua traceback (the runtime splits the two apart again).
pub fn messageHandler(lua: *Lua) i32 {
    const text = lua.toStringEx(1);
    lua.traceback(lua, text, 1);
    return 1;
}

// ─── Shared helpers ─────────────────────────────────────────────────────────

/// Raise a Lua error with a formatted message. Never returns: Lua unwinds to
/// the enclosing `protectedCall`, so callers must hold no Zig resources.
pub fn raise(lua: *Lua, comptime fmt: []const u8, args: anytype) noreturn {
    var buffer: [256]u8 = undefined;
    const text: [:0]const u8 = std.mem.printSentinel(&buffer, fmt, args, 0) catch
        "script error (message too long)";
    lua.raiseErrorStr("%s", .{text.ptr});
}

/// **What the engine holds, handed to Lua without losing it.** A Lua error
/// (no memory left, most of all) leaves a binding by jumping over its
/// `defer`s, so memory such a `defer` was to give back is lost each time. `from`
/// calls `push` with `context` in a protected call of its own; the caller then
/// frees what it holds, whatever happened, and answers with `results`:
///
///     const handover = Handover.from(lua, &units, pushUnits);
///     self.allocator.free(units);
///     return handover.results(lua);
///
/// A binding that needs no Lua while it holds memory leaves the work to a
/// function that returns its error instead (`destroyTree`, `seenRaycast`).
/// `lost_memory_tests.zig` fails for a `defer` in a function that has `lua`.
pub const Handover = struct {
    /// How high the stack stood before the call.
    before: i32,
    failed: bool,

    /// `push` leaves its results on the stack and answers how many, as any
    /// function of Lua's does; it may raise. `context` is a pointer.
    pub fn from(lua: *Lua, context: anytype, comptime push: fn (*Lua, @TypeOf(context)) i32) Handover {
        const inner = struct {
            fn call(state: *Lua) i32 {
                const given = state.toPointer(1) orelse return 0;
                state.setTop(0);
                return push(state, @ptrCast(@alignCast(@constCast(given))));
            }
        };
        const before = lua.getTop();
        lua.pushFunction(zlua.wrap(inner.call));
        lua.pushLightUserdata(@ptrCast(context));
        lua.protectedCall(.{ .args = 1, .results = zlua.mult_return }) catch return .{ .before = before, .failed = true };
        return .{ .before = before, .failed = false };
    }

    /// What the binding returns. Raises the error `push` raised, so nothing of
    /// the engine's may be held here.
    pub fn results(self: Handover, lua: *Lua) i32 {
        if (self.failed) lua.raiseError();
        return lua.getTop() - self.before;
    }
};

/// **What an event of the engine's tells the scripts**, as a registry ref, when
/// a script's own call may have brought it about (the `cue` of its
/// `zigame.cue`). `push` leaves the table on the stack, called with `context`
/// as by `Handover.from`: at the script's memory cap it raises, and an error
/// would jump out of whatever the engine is in the middle of. Null then: the
/// event is not told.
pub fn payloadOf(self: *ScriptRuntime, context: anytype, comptime push: fn (*Lua, @TypeOf(context)) void) ?i32 {
    const Making = struct {
        context: @TypeOf(context),
        ref: i32 = zlua.no_ref,

        fn make(state: *Lua, making: *@This()) i32 {
            push(state, making.context);
            making.ref = takeRefOn(state);
            return 0;
        }
    };
    var making = Making{ .context = context };
    const handover = Handover.from(self.lua, &making, Making.make);
    self.lua.setTop(handover.before);
    return if (handover.failed) null else making.ref;
}

fn readOnlyError(lua: *Lua) i32 {
    raise(lua, "the zigame API is read-only", .{});
}

/// Every binding that changes the game starts here. While the console runs a
/// read-only line — the agent's `eval`, every watch — it raises instead:
/// read-only is the runtime's rule, not the shape of the
/// environment the line runs in, so an entity handle found INSIDE a component
/// (`Cam.FollowCamera.target`) or handed back by a raycast is held to it too.
/// `what` is a literal: a chunk that may be taken back keeps it
/// (`writing_calls.zig`), and a new one is said to stay until
/// `ops/lua_take_back.zig` lists it.
pub fn refuseReadOnly(lua: *Lua, what: []const u8) void {
    const self = ScriptRuntime.fromState(lua);
    if (self.read_only) raise(lua, "read-only: {s} would change the game", .{what});
    if (self.writing_calls) |calls| calls.note(what);
}

/// Take a registry reference to the value on top of *this* state's stack (the
/// registry is shared by every thread, so a coroutine may do this too).
pub fn takeRefOn(lua: *Lua) i32 {
    return lua.ref(zlua.registry_index);
}

/// Push a registry reference onto *this* state's stack. Bindings must use this
/// rather than `ScriptRuntime.pushRef`: inside `zigame.spawn` the running state
/// is the coroutine, not the main one.
pub fn pushRefOn(lua: *Lua, ref: i32) void {
    if (ref == zlua.no_ref) {
        lua.pushNil();
        return;
    }
    _ = lua.getIndexRaw(zlua.registry_index, ref);
}

pub fn currentInstance(self: *ScriptRuntime, lua: *Lua) *Instance {
    return self.current orelse raise(lua, "this function only works inside a script", .{});
}

/// The component described by the string argument at `index`.
fn metaArg(self: *ScriptRuntime, lua: *Lua, index: i32) *const ComponentMeta {
    const name = lua.checkString(index);
    return self.meta_cache.lookup(lua, self.registry, name) orelse
        raise(lua, "unknown component \"{s}\"", .{name});
}

/// **The components scripts named last** (`ScriptRuntime.meta_cache`): a
/// script that sets `"Transform"` on ten thousand entities names the same
/// component every call, and the registry answers a name with two hash
/// lookups. A slot holds a registry index; it answers only while that index
/// is still registered and its component still has the name asked for, so a
/// native library's reload (`ComponentRegistry.truncate`) can never leave a
/// script writing through a component that is gone.
pub const MetaCache = struct {
    const empty_slot = std.math.maxInt(u32);
    slots: [4]u32 = @splat(empty_slot),
    /// The slot the next miss replaces (round robin).
    next: u8 = 0,

    pub fn lookup(cache: *MetaCache, lua: *Lua, registry: *const core.ecs.ComponentRegistry, name: []const u8) ?*const ComponentMeta {
        const metas = registry.allMetas();
        for (cache.slots) |slot| {
            if (slot < metas.len and std.mem.eql(u8, metas[slot].name, name)) return &metas[slot];
        }
        const meta = old_lua.hearing(lua, core.ecs.ComponentRegistry.getMetaByName, .{ registry, name }) orelse return null;
        const index = (@intFromPtr(meta) - @intFromPtr(metas.ptr)) / @sizeOf(ComponentMeta);
        cache.slots[cache.next] = @intCast(index);
        cache.next = @intCast((cache.next + 1) % cache.slots.len);
        return meta;
    }
};

/// The entity id of an entity handle (or a plain id) at `index`.
pub fn entityArg(lua: *Lua, index: i32) Entity {
    const absolute = lua.absIndex(index);
    switch (lua.typeOf(absolute)) {
        .number => {
            const raw = lua.toInteger(absolute) catch raise(lua, "expected an entity id", .{});
            return std.math.cast(Entity, raw) orelse raise(lua, "entity id {d} is out of range", .{raw});
        },
        .table => {
            _ = lua.pushString("id");
            const kind = lua.getTableRaw(absolute);
            if (kind != .number) {
                lua.pop(1);
                raise(lua, "expected an entity (a table with an id)", .{});
            }
            const raw = lua.toInteger(-1) catch {
                lua.pop(1);
                raise(lua, "expected an entity (a table with an id)", .{});
            };
            lua.pop(1);
            return std.math.cast(Entity, raw) orelse raise(lua, "entity id {d} is out of range", .{raw});
        },
        else => raise(lua, "expected an entity, got {s}", .{lua.typeNameIndex(absolute)}),
    }
}

/// Push a handle table for `entity` (`{ id = … }` plus the entity metatable).
pub fn pushEntityHandle(self: *ScriptRuntime, lua: *Lua, entity: Entity) void {
    lua.createTable(0, 1);
    lua.pushInteger(@intCast(entity));
    lua.setField(-2, "id");
    pushRefOn(lua, self.entity_meta_ref);
    lua.setMetatable(-2);
}

/// Push a cancel handle for a timer, listener or coroutine id.
pub fn pushHandle(self: *ScriptRuntime, lua: *Lua, id: u32) void {
    lua.createTable(0, 1);
    lua.pushInteger(@intCast(id));
    lua.setField(-2, "id");
    pushRefOn(lua, self.handle_meta_ref);
    lua.setMetatable(-2);
}

fn handleId(lua: *Lua, index: i32) u32 {
    const absolute = lua.absIndex(index);
    if (lua.typeOf(absolute) == .number) {
        const raw = lua.toInteger(absolute) catch raise(lua, "expected a handle", .{});
        return std.math.cast(u32, raw) orelse raise(lua, "expected a handle", .{});
    }
    if (lua.typeOf(absolute) != .table) raise(lua, "expected a handle", .{});
    _ = lua.pushString("id");
    if (lua.getTableRaw(absolute) != .number) {
        lua.pop(1);
        raise(lua, "expected a handle", .{});
    }
    const raw = lua.toInteger(-1) catch {
        lua.pop(1);
        raise(lua, "expected a handle", .{});
    };
    lua.pop(1);
    return std.math.cast(u32, raw) orelse raise(lua, "expected a handle", .{});
}

// ─── Entity handle ──────────────────────────────────────────────────────────

/// `__index`: `name` is answered from the World (so it is never stale), every
/// other key comes from the shared method table.
/// `self.fields` — the values of what this script declared, as a plain table:
/// `self.fields.speed`. A snapshot, like `self:get(…)`: the values live in the
/// `Script` component (and so in the scene file), and the way to change one is
/// the drawer, the scene file or `set_component`, not a script.
fn pushScriptFields(self: *ScriptRuntime, lua: *Lua, entity: Entity) void {
    const script = self.world.getComponent(entity, core.components.ScriptComponent) orelse {
        lua.newTable();
        return;
    };
    const declaration = self.fields.get(script.getPath()) orelse {
        lua.newTable();
        return;
    };
    const bytes = std.mem.asBytes(script);
    lua.createTable(0, @intCast(declaration.descriptors.len));
    for (declaration.descriptors) |*descriptor| {
        _ = lua.pushString(descriptor.name);
        pushFieldValue(self, lua, descriptor, bytes.ptr);
        lua.setTable(-3);
    }
}

fn entityIndex(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    if (lua.typeOf(2) != .string) {
        lua.pushNil();
        return 1;
    }
    const key = lua.toString(2) catch {
        lua.pushNil();
        return 1;
    };
    if (std.mem.eql(u8, key, "name")) {
        const entity = entityArg(lua, 1);
        if (self.world.getName(entity)) |name| {
            _ = lua.pushString(name);
        } else lua.pushNil();
        return 1;
    }
    if (std.mem.eql(u8, key, "fields")) {
        pushScriptFields(self, lua, entityArg(lua, 1));
        return 1;
    }
    pushRefOn(lua, self.entity_methods_ref);
    lua.pushValue(2);
    if (lua.getTableRaw(-2) == .nil) old_lua.pushEntityMethod(lua);
    return 1;
}

fn entityEquals(lua: *Lua) i32 {
    const left = entityArg(lua, 1);
    const right = entityArg(lua, 2);
    lua.pushBoolean(left == right);
    return 1;
}

fn entityToString(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    var buffer: [96]u8 = undefined;
    const name = self.world.getName(entity) orelse "";
    const text: []const u8 = std.mem.print(&buffer, "entity {d} \"{s}\"", .{ entity, name }) catch "entity";
    _ = lua.pushString(text);
    return 1;
}

fn entityHas(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const meta = metaArg(self, lua, 2);
    lua.pushBoolean(self.world.hasComponentByMeta(entity, meta));
    return 1;
}

fn entityGet(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const meta = metaArg(self, lua, 2);
    const stored = self.world.getComponentByMeta(entity, meta) orelse {
        lua.pushNil();
        return 1;
    };
    var staging: Staging = undefined;
    pushComponentTable(self, lua, meta, staging.take(lua, meta, stored));
    return 1;
}

fn entitySet(lua: *Lua) i32 {
    refuseReadOnly(lua, "entity:set");
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const meta = metaArg(self, lua, 2);
    lua.checkType(3, .table);
    const stored = self.world.getComponentByMeta(entity, meta) orelse
        raise(lua, "entity {d} has no {s} (add it first)", .{ entity, meta.name });
    var staging: Staging = undefined;
    const bytes = staging.take(lua, meta, stored);
    if (isScript(meta)) {
        applyScriptTable(self, lua, meta, bytes, 3, .where_they_are);
    } else applyComponentTable(lua, meta, bytes, 3);
    commitComponent(self, lua, entity, meta, bytes);
    return 0;
}

fn entityAdd(lua: *Lua) i32 {
    refuseReadOnly(lua, "entity:add");
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const meta = metaArg(self, lua, 2);
    const fresh = !self.world.hasComponentByMeta(entity, meta);
    // This insert is the last moment the store may move under us; the bytes are
    // copied out of it before anything calls back into Lua.
    const stored = self.world.ensureComponentByMeta(entity, meta) catch |err|
        raise(lua, "cannot add {s} to entity {d}: {s}", .{ meta.name, entity, @errorName(err) });
    var staging: Staging = undefined;
    const bytes = staging.take(lua, meta, stored);
    if (!lua.isNoneOrNil(3)) {
        lua.checkType(3, .table);
        if (isScript(meta)) {
            applyScriptTable(self, lua, meta, bytes, 3, if (fresh) .at_the_defaults else .where_they_are);
        } else applyComponentTable(lua, meta, bytes, 3);
        commitComponent(self, lua, entity, meta, bytes);
    }
    pushComponentTable(self, lua, meta, bytes);
    return 1;
}

fn entityRemove(lua: *Lua) i32 {
    refuseReadOnly(lua, "entity:remove");
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const meta = metaArg(self, lua, 2);
    const had = self.world.hasComponentByMeta(entity, meta);
    self.world.removeComponentByMeta(entity, meta);
    lua.pushBoolean(had);
    return 1;
}

fn entityParent(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const parent = self.world.getParent(entity) orelse {
        lua.pushNil();
        return 1;
    };
    pushEntityHandle(self, lua, parent);
    return 1;
}

fn entitySetParent(lua: *Lua) i32 {
    refuseReadOnly(lua, "entity:set_parent");
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    if (!self.world.isAlive(entity)) {
        lua.pushBoolean(false);
        return 1;
    }
    if (lua.isNoneOrNil(2)) {
        self.world.clearParent(entity);
        if (self.world_hook) |hook| hook.afterReparent(hook.ctx, entity);
        lua.pushBoolean(true);
        return 1;
    }
    const parent = entityArg(lua, 2);
    self.world.setParent(entity, parent) catch {
        lua.pushBoolean(false);
        return 1;
    };
    if (self.world_hook) |hook| hook.afterReparent(hook.ctx, entity);
    lua.pushBoolean(true);
    return 1;
}

fn entityChildren(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const count = if (self.world.getChildren(entity)) |children| children.len else 0;
    lua.createTable(std.math.cast(i32, count) orelse 0, 0);
    // Look the list up again for every child: each handle is a Lua
    // allocation, which may run a `__gc` finalizer that reparents entities
    // and moves the children storage under a slice held across it.
    var index: usize = 0;
    while (index < count) : (index += 1) {
        const children = self.world.getChildren(entity) orelse break;
        if (index >= children.len) break;
        pushEntityHandle(self, lua, children[index]);
        lua.setIndexRaw(-2, @intCast(index + 1));
    }
    return 1;
}

fn findChildRecursive(world: *const core.ecs.World, parent: Entity, name: []const u8, depth: u32) ?Entity {
    if (depth >= 64) return null;
    for (world.getChildren(parent) orelse &.{}) |child| {
        if (world.getName(child)) |cname| {
            if (std.mem.eql(u8, cname, name)) return child;
        }
        if (findChildRecursive(world, child, name, depth + 1)) |found| return found;
    }
    return null;
}

fn entityFindChild(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const name = lua.checkString(2);
    const found = findChildRecursive(self.world, entity, name, 0) orelse {
        lua.pushNil();
        return 1;
    };
    pushEntityHandle(self, lua, found);
    return 1;
}

fn entityWorldPosition(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    if (!self.world.isAlive(entity)) {
        lua.pushNil();
        return 1;
    }
    const transform = core.world_matrices.transformOf(self.world, entity);
    pushVec3(lua, transform.position);
    return 1;
}

fn entityWorldRotation(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    if (!self.world.isAlive(entity)) {
        lua.pushNil();
        return 1;
    }
    const transform = core.world_matrices.transformOf(self.world, entity);
    lua.createTable(4, 4);
    const quat_keys = [_][:0]const u8{ "x", "y", "z", "w" };
    inline for (0..4) |lane| {
        lua.pushNumber(transform.rotation[lane]);
        lua.setField(-2, quat_keys[lane]);
        lua.pushNumber(transform.rotation[lane]);
        lua.setIndexRaw(-2, @intCast(lane + 1));
    }
    return 1;
}

fn entityDestroyTree(lua: *Lua) i32 {
    refuseReadOnly(lua, "entity:destroy_tree");
    const self = ScriptRuntime.fromState(lua);
    const root = entityArg(lua, 1);
    if (!self.world.isAlive(root)) {
        lua.pushInteger(0);
        return 1;
    }
    lua.pushInteger(destroyTree(self, root) catch raise(lua, "out of memory", .{}));
    return 1;
}

/// Removes `root` and all below it, children first; how many there were.
fn destroyTree(self: *ScriptRuntime, root: Entity) error{OutOfMemory}!i64 {
    var to_destroy: std.ArrayList(Entity) = .empty;
    defer to_destroy.deinit(self.allocator);
    try to_destroy.append(self.allocator, root);
    var idx: usize = 0;
    while (idx < to_destroy.items.len) : (idx += 1) {
        try to_destroy.appendSlice(self.allocator, self.world.getChildren(to_destroy.items[idx]) orelse &.{});
    }
    var count: i64 = 0;
    var rev: usize = to_destroy.items.len;
    while (rev > 0) {
        rev -= 1;
        if (self.world.isAlive(to_destroy.items[rev])) {
            self.world.destroyEntity(to_destroy.items[rev]);
            count += 1;
        }
    }
    return count;
}

// ─── Transform shortcuts ────────────────────────────────────────────────────

/// **The Transform without a table** (docs/SCRIPTING.md → "What a script
/// costs"): `entity:position()` answers `x, y, z` and `entity:set_position(x,
/// y, z)` writes them, where `get("Transform")` builds four tables and
/// `set("Transform", { position = … })` reads two. Moving things is most of
/// what a game's scripts do every step. `rotation` (a quaternion `x, y, z, w`)
/// and `scale` work the same way. The local values, as `get`/`set` see them.
const TransformLane = enum {
    position,
    rotation,
    scale,

    fn count(lane: TransformLane) usize {
        return if (lane == .rotation) 4 else 3;
    }
};

fn transformLanes(transform: *const core.Transform, comptime lane: TransformLane) [4]f32 {
    const vector = @field(transform, @tagName(lane));
    return .{ vector[0], vector[1], vector[2], vector[3] };
}

/// `entity:position()` and kin: the lanes as numbers, or nil when the entity
/// has no Transform (as `get` answers).
fn pushTransformLanes(lua: *Lua, comptime lane: TransformLane) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const transform = self.world.getComponent(entity, core.Transform) orelse {
        lua.pushNil();
        return 1;
    };
    const lanes = transformLanes(transform, lane);
    for (lanes[0..lane.count()]) |value| lua.pushNumber(value);
    return @intCast(lane.count());
}

/// `entity:set_position(x, y, z)` and kin. A nil keeps that lane, as a
/// vector write that leaves a lane out does (`set_position(nil, 2)` moves y
/// only). Every argument is read before the Transform is touched, and none
/// of them can run script code (they are plain numbers), so the store is
/// written in place.
fn writeTransformLanes(lua: *Lua, comptime lane: TransformLane) i32 {
    const what = "set_" ++ @tagName(lane);
    refuseReadOnly(lua, "entity:" ++ what);
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    var given: [4]?f32 = @splat(null);
    for (0..lane.count()) |index| {
        const argument: i32 = @intCast(index + 2);
        switch (lua.typeOf(argument)) {
            .none, .nil => {},
            .number => given[index] = @floatCast(lua.toNumber(argument) catch unreachable),
            else => raise(lua, what ++ ": {s} must be a number or nil", .{axis_keys[index]}),
        }
    }
    const transform = self.world.getComponentMut(entity, core.Transform) orelse
        raise(lua, "entity {d} has no Transform (add it first)", .{entity});
    const vector = &@field(transform, @tagName(lane));
    var lanes: [4]f32 = vector.*;
    for (given[0..lane.count()], 0..) |value, index| {
        if (value) |number| lanes[index] = number;
    }
    vector.* = lanes;
    return 0;
}

fn entityPosition(lua: *Lua) i32 {
    return pushTransformLanes(lua, .position);
}

fn entitySetPosition(lua: *Lua) i32 {
    return writeTransformLanes(lua, .position);
}

fn entityRotation(lua: *Lua) i32 {
    return pushTransformLanes(lua, .rotation);
}

fn entitySetRotation(lua: *Lua) i32 {
    return writeTransformLanes(lua, .rotation);
}

fn entityScale(lua: *Lua) i32 {
    return pushTransformLanes(lua, .scale);
}

fn entitySetScale(lua: *Lua) i32 {
    return writeTransformLanes(lua, .scale);
}

// ─── Components ⇄ Lua tables (registry-driven) ──────────────────────────────

/// The largest built-in component, so one component fits in a stack buffer.
/// A registry may also hold components the engine does not ship (a game's own,
/// a test's); one larger than this is refused with a script error rather than
/// smashing the buffer.
const max_component_bytes = blk: {
    var largest: usize = 64;
    for (core.components.builtin_metas) |meta| largest = @max(largest, meta.size);
    break :blk largest;
};

/// What the component stores align their elements to, so a staged copy is laid
/// out exactly like the stored one.
const component_alignment = core.ecs.component_meta_mod.max_component_alignment;

/// A component's bytes, copied out of its store for the duration of a binding.
///
/// **No pointer into a component store may be held across a call into Lua.**
/// Reading a lane out of a vector table (`{ position = t }`) runs `t`'s
/// `__index`, and building the table `get` returns allocates, which can run a
/// `__gc` finaliser — both are ordinary Lua functions, and either can call back
/// into these bindings and add the same component to *another* entity. That
/// insert grows the store and frees the page the pointer addressed: the write
/// then lands in freed memory and the component keeps its old value (the
/// hazard `ecs/erased_store.zig` describes and cannot fix from inside the
/// container — it re-derives an aliased source it is *handed*, but a pointer
/// the caller kept is beyond its reach; `ops.duplicate` had the same bug).
///
/// So a binding copies the component out, applies the Lua table to the copy,
/// and writes it back through `setComponentByMeta`, which resolves the store
/// slot again. A metamethod that moved every component of that type in the
/// meantime therefore costs nothing, and one that removed this entity's
/// component gets it back with the write it asked for.
const Staging = struct {
    bytes: [max_component_bytes]u8 align(component_alignment) = undefined,

    /// Copy `meta.size` bytes out of the store and return the copy.
    fn take(self: *Staging, lua: *Lua, meta: *const ComponentMeta, stored: [*]const u8) [*]u8 {
        if (meta.size > self.bytes.len) {
            raise(lua, "{s} is {d} bytes, over the {d}-byte scripting staging buffer", .{
                meta.name,
                meta.size,
                self.bytes.len,
            });
        }
        @memcpy(self.bytes[0..meta.size], stored[0..meta.size]);
        return &self.bytes;
    }
};

/// Write a staged component back to its entity.
fn commitComponent(
    self: *ScriptRuntime,
    lua: *Lua,
    entity: Entity,
    meta: *const ComponentMeta,
    bytes: [*]const u8,
) void {
    self.world.setComponentByMeta(entity, meta, bytes[0..meta.size]) catch |err|
        raise(lua, "cannot write {s} to entity {d}: {s}", .{ meta.name, entity, @errorName(err) });
}

/// Build the Lua table for one component by walking its descriptors. A row
/// table (`Trigger.reactions`, `Variables.vars`) becomes an array of row
/// tables, the shape `applyComponentTable` takes back.
fn pushComponentTable(self: *ScriptRuntime, lua: *Lua, meta: *const ComponentMeta, ptr: [*]const u8) void {
    lua.createTable(0, @intCast(meta.fields.len + meta.rows.len));
    for (meta.fields) |*descriptor| {
        _ = lua.pushString(descriptor.name);
        pushFieldValue(self, lua, descriptor, ptr);
        lua.setTable(-3);
    }
    for (meta.rows) |*table| {
        _ = lua.pushString(table.name);
        const count = field_access.rowCount(ptr, table);
        lua.createTable(@intCast(count), 0);
        for (0..count) |index| {
            const row = field_access.rowPtr(ptr, table, index);
            if (table.numbers) {
                pushFieldValue(self, lua, &table.fields[0], row);
                lua.setIndexRaw(-2, @intCast(index + 1));
                continue;
            }
            lua.createTable(0, @intCast(table.fields.len));
            for (table.fields) |*descriptor| {
                _ = lua.pushString(descriptor.name);
                pushFieldValue(self, lua, descriptor, row);
                lua.setTable(-3);
            }
            if (meta.renamed_inside) old_lua.answerToOldFields(lua, meta, table);
            lua.setIndexRaw(-2, @intCast(index + 1));
        }
        lua.setTable(-3);
    }
    if (meta.renamed_inside) old_lua.answerToOldFields(lua, meta, null);
}

/// `meta.field(name)`, which says an old name it goes through.
fn fieldNamed(lua: *Lua, meta: *const ComponentMeta, name: []const u8) ?*const FieldDescriptor {
    if (!meta.renamed_inside) return meta.field(name);
    return old_lua.hearing(lua, ComponentMeta.field, .{ meta, name });
}

/// `meta.rowTable(name)`, the same way.
fn rowTableNamed(lua: *Lua, meta: *const ComponentMeta, name: []const u8) ?*const core.ecs.RowsDescriptor {
    if (!meta.renamed_inside) return meta.rowTable(name);
    return old_lua.hearing(lua, ComponentMeta.rowTable, .{ meta, name });
}

fn pushFieldValue(self: *ScriptRuntime, lua: *Lua, descriptor: *const FieldDescriptor, ptr: [*]const u8) void {
    switch (descriptor.field_type) {
        .float => lua.pushNumber(field_access.readFloat(ptr, descriptor)),
        .int => lua.pushInteger(field_access.readInt(ptr, descriptor)),
        .bool => lua.pushBoolean(field_access.readBool(ptr, descriptor)),
        .vec2, .vec3, .vec4, .color => pushVector(lua, descriptor, field_access.readLanes(ptr, descriptor)),
        .string => _ = lua.pushString(field_access.readString(ptr, descriptor)),
        .enum_field => {
            if (field_access.readEnumName(ptr, descriptor)) |name| {
                _ = lua.pushString(name);
            } else lua.pushNil();
        },
        .entity => {
            const entity = field_access.readEntity(ptr, descriptor);
            if (entity == null_entity or !self.world.isAlive(entity)) {
                lua.pushNil();
            } else pushEntityHandle(self, lua, entity);
        },
    }
}

fn pushVector(lua: *Lua, descriptor: *const FieldDescriptor, lanes: [4]f32) void {
    const count = descriptor.field_type.lanes();
    lua.createTable(@intCast(count), @intCast(count * 2));
    for (0..count) |lane| {
        lua.pushNumber(lanes[lane]);
        lua.setField(-2, axis_keys[lane]);
        lua.pushNumber(lanes[lane]);
        lua.setIndexRaw(-2, @intCast(lane + 1));
        if (descriptor.field_type == .color) {
            lua.pushNumber(lanes[lane]);
            lua.setField(-2, color_keys[lane]);
        }
    }
}

/// Write the fields a Lua table lists into a component; fields the table omits
/// are untouched. `ptr` is always a STAGED copy (`Staging`), written back only
/// after the whole table applied, so a rejected table leaves the component as
/// it was, and the table is read once: checking every value in a first pass
/// and writing in a second read it twice (and ran a metatable's `__index`
/// twice) for nothing the copy did not already give. A row table's list is
/// replaced whole, as a scene file and `set_component` do (`row_tables.zig`).
fn applyComponentTable(lua: *Lua, meta: *const ComponentMeta, ptr: [*]u8, table_index: i32) void {
    const table = lua.absIndex(table_index);
    lua.pushNil();
    while (lua.next(table)) {
        const key = fieldName(lua, meta);
        if (fieldNamed(lua, meta, key)) |descriptor| {
            if (!saidAnew(lua, table, key, descriptor)) applyField(lua, meta, descriptor, ptr, lua.getTop());
        } else if (rowTableNamed(lua, meta, key)) |rows| {
            if (!saidAnew(lua, table, key, rows)) applyRowTable(lua, meta, rows, ptr);
        } else raise(lua, "{s} has no field \"{s}\"", .{ meta.name, key });
        lua.pop(1);
    }
}

/// The key of a table being walked (`lua.next`), which names a field of `meta`.
fn fieldName(lua: *Lua, meta: *const ComponentMeta) []const u8 {
    if (lua.typeOf(-2) != .string) raise(lua, "{s}: field names must be strings", .{meta.name});
    return lua.toString(-2) catch unreachable;
}

fn isScript(meta: *const ComponentMeta) bool {
    return meta.type_id == core.components.script_meta.type_id;
}

/// **A `Script`'s table**: its own fields (`path`, `enabled`), then the ones
/// its file declares (`zigame.fields`), in the two passes a scene file's take
/// (`serialization.applyComponentJsonRegistryDiag`), since the path decides
/// what is declared. `at_the_defaults` starts every declared field at what the
/// file says, as a new `Script` does; so does a table that names another file
/// and values for it.
fn applyScriptTable(self: *ScriptRuntime, lua: *Lua, meta: *const ComponentMeta, ptr: [*]u8, table_index: i32, start: enum { where_they_are, at_the_defaults }) void {
    const table = lua.absIndex(table_index);
    const path_field = meta.field("path").?;
    var old_path: [@sizeOf(@FieldType(core.components.ScriptComponent, "path"))]u8 = undefined;
    const old = std.mem.print(&old_path, "{s}", .{field_access.readString(ptr, path_field)}) catch "";

    var declared = false;
    lua.pushNil();
    while (lua.next(table)) {
        const key = fieldName(lua, meta);
        if (fieldNamed(lua, meta, key)) |descriptor| {
            if (!saidAnew(lua, table, key, descriptor)) applyField(lua, meta, descriptor, ptr, lua.getTop());
        } else declared = true;
        lua.pop(1);
    }

    const path = field_access.readString(ptr, path_field);
    if (start == .at_the_defaults or (declared and !std.mem.eql(u8, old, path))) {
        self.fields.applyDefaults(path, ptr[script_fields.valuesOffset()..][0..script_fields.values_capacity]);
    }
    if (!declared) return;
    const declaration = self.fields.get(path);
    lua.pushNil();
    while (lua.next(table)) {
        const key = fieldName(lua, meta);
        if (meta.field(key) == null) {
            const descriptor = (if (declaration) |it| it.field(key) else null) orelse
                raise(lua, "{s} has no field \"{s}\" (it is not among the zigame.fields of {s})", .{ meta.name, key, path });
            applyField(lua, meta, descriptor, ptr, lua.getTop());
        }
        lua.pop(1);
    }
}

/// Whether `key`, which the script's `table` says, is an old name of what it
/// names (a field, a list of rows) and the table says that by a newer one too:
/// that one counts.
fn saidAnew(lua: *Lua, table: i32, key: []const u8, named: anytype) bool {
    return old_name.isSaidAnew(Keys{ .lua = lua, .table = table }, key, named.name, named.was);
}

/// The names a script's table says, for `old_name.isSaidAnew`.
const Keys = struct {
    lua: *Lua,
    table: i32,

    pub fn contains(self: Keys, name: []const u8) bool {
        _ = self.lua.pushString(name);
        defer self.lua.pop(1);
        return self.lua.getTableRaw(self.table) != .nil;
    }
};

/// Replace every row of `rows` in the staged copy with the list at the top of
/// the stack, and say the old names in it. Nothing is held when it raises.
fn applyRowTable(lua: *Lua, meta: *const ComponentMeta, rows: *const core.ecs.RowsDescriptor, ptr: [*]u8) void {
    lua.checkStackErr(row_tables.stack_slots, "the rows are nested too deep");
    var diag: core.serialization.Diag = .{};
    const allocator = ScriptRuntime.fromState(lua).allocator;
    const applied = if (meta.renamed_inside)
        old_lua.hearing(lua, row_tables.apply, .{ allocator, lua, meta, rows, ptr, -1, &diag })
    else
        row_tables.apply(allocator, lua, meta, rows, ptr, -1, &diag);
    applied catch |err| switch (err) {
        error.OutOfMemory => raise(lua, "not enough memory for the rows of {s}.{s}", .{ meta.name, rows.name }),
        // `raise` keeps a byte of its own at the end.
        error.Refused => raise(lua, "{s}", .{diag.message()[0..@min(diag.message().len, 255)]}),
    };
}

fn applyField(
    lua: *Lua,
    meta: *const ComponentMeta,
    descriptor: *const FieldDescriptor,
    ptr: [*]u8,
    value: i32,
) void {
    switch (descriptor.field_type) {
        .float => {
            const number = numberArg(lua, meta, descriptor, value);
            checkRange(lua, meta, descriptor, number);
            field_access.writeFloat(ptr, descriptor, number);
        },
        .int => {
            const integer = checkedInt(lua, meta, descriptor, numberArg(lua, meta, descriptor, value));
            field_access.writeInt(ptr, descriptor, integer) catch unreachable;
        },
        .bool => {
            if (lua.typeOf(value) != .boolean) {
                raise(lua, "{s}.{s} must be true or false", .{ meta.name, descriptor.name });
            }
            field_access.writeBool(ptr, descriptor, lua.toBoolean(value));
        },
        .vec2, .vec3, .vec4, .color => {
            const lanes = readVector(lua, meta, descriptor, ptr, value);
            field_access.writeLanes(ptr, descriptor, lanes);
        },
        .string => {
            if (lua.typeOf(value) != .string) {
                raise(lua, "{s}.{s} must be a string", .{ meta.name, descriptor.name });
            }
            const text = lua.toString(value) catch unreachable;
            if (descriptor.capacity == 0 or text.len > descriptor.capacity - 1) {
                raise(lua, "{s}.{s} is too long ({d} bytes, max {d})", .{
                    meta.name,
                    descriptor.name,
                    text.len,
                    descriptor.capacity -| 1,
                });
            }
            field_access.writeString(ptr, descriptor, text) catch unreachable;
        },
        .enum_field => {
            if (lua.typeOf(value) != .string) {
                raise(lua, "{s}.{s} must be one of the variant names", .{ meta.name, descriptor.name });
            }
            const name = lua.toString(value) catch unreachable;
            const index = (if (descriptor.old_words.len == 0) descriptor.word(name) else old_lua.hearing(lua, FieldDescriptor.word, .{ descriptor, name })) orelse
                raiseVariants(lua, meta, descriptor, name);
            field_access.writeEnumIndex(ptr, descriptor, index) catch unreachable;
        },
        .entity => {
            const entity: Entity = if (lua.isNoneOrNil(value)) null_entity else entityArg(lua, value);
            field_access.writeEntity(ptr, descriptor, entity);
        },
    }
}

/// `number` as the value of the int field `descriptor`, or a script error
/// naming why not: not whole, outside the field's range, or too big for the
/// field's bytes. Checked on a scratch copy, so nothing is written yet.
fn checkedInt(lua: *Lua, meta: *const ComponentMeta, descriptor: *const FieldDescriptor, number: f64) i64 {
    if (!std.math.isFinite(number) or @floor(number) != number) {
        raise(lua, "{s}.{s} must be a whole number", .{ meta.name, descriptor.name });
    }
    checkRange(lua, meta, descriptor, number);
    // A field with no declared range has limits of ±inf, so the range
    // check passes 1e19 — which no i64 holds.
    const i64_limit: f64 = 9223372036854775808.0; // 2^63
    if (number >= i64_limit or number < -i64_limit) {
        raise(lua, "{s}.{s}: {d} does not fit a {d}-bit integer", .{ meta.name, descriptor.name, number, descriptor.size * 8 });
    }
    const integer: i64 = @intFromFloat(number);
    var scratch: [8]u8 = @splat(0);
    var probe = descriptor.*;
    probe.offset = 0;
    field_access.writeInt(&scratch, &probe, integer) catch raise(
        lua,
        "{s}.{s}: {d} does not fit a {d}-bit integer",
        .{ meta.name, descriptor.name, integer, descriptor.size * 8 },
    );
    return integer;
}

fn numberArg(lua: *Lua, meta: *const ComponentMeta, descriptor: *const FieldDescriptor, value: i32) f64 {
    if (lua.typeOf(value) != .number) {
        raise(lua, "{s}.{s} must be a number", .{ meta.name, descriptor.name });
    }
    return lua.toNumber(value) catch raise(lua, "{s}.{s} must be a number", .{ meta.name, descriptor.name });
}

fn checkRange(lua: *Lua, meta: *const ComponentMeta, descriptor: *const FieldDescriptor, number: f64) void {
    if (!std.math.isFinite(number)) {
        raise(lua, "{s}.{s} must be a finite number", .{ meta.name, descriptor.name });
    }
    if (number < descriptor.min or number > descriptor.max) {
        raise(lua, "{s}.{s} must be between {d} and {d} (got {d})", .{
            meta.name,
            descriptor.name,
            descriptor.min,
            descriptor.max,
            number,
        });
    }
}

fn raiseVariants(lua: *Lua, meta: *const ComponentMeta, descriptor: *const FieldDescriptor, name: []const u8) noreturn {
    var buffer: [192]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.print("{s}.{s}: unknown variant \"{s}\" (expected one of: ", .{ meta.name, descriptor.name, name }) catch {};
    for (descriptor.enum_names, 0..) |candidate, index| {
        writer.print("{s}{s}", .{ if (index == 0) "" else ", ", candidate }) catch break;
    }
    writer.writeByte(')') catch {};
    raise(lua, "{s}", .{writer.buffered()});
}

/// Read the lanes a table names, keeping the component's current value for the
/// ones it leaves out (`{ y = 2 }` moves only the y lane).
fn readVector(
    lua: *Lua,
    meta: *const ComponentMeta,
    descriptor: *const FieldDescriptor,
    ptr: [*]const u8,
    value: i32,
) [4]f32 {
    if (lua.typeOf(value) != .table) {
        raise(lua, "{s}.{s} must be a table like {{ x = 1, y = 2 }}", .{ meta.name, descriptor.name });
    }
    var lanes = field_access.readLanes(ptr, descriptor);
    const count = descriptor.field_type.lanes();
    for (0..count) |lane| {
        const number = tableNumber(lua, value, axis_keys[lane]) orelse
            (if (descriptor.field_type == .color) tableNumber(lua, value, color_keys[lane]) else null) orelse
            tableIndexNumber(lua, value, @intCast(lane + 1)) orelse continue;
        if (descriptor.bounded_lanes) checkRange(lua, meta, descriptor, number);
        lanes[lane] = @floatCast(number);
    }
    return lanes;
}

pub fn tableNumber(lua: *Lua, table: i32, key: [:0]const u8) ?f64 {
    defer lua.pop(1);
    if (lua.getField(table, key) != .number) return null;
    return lua.toNumber(-1) catch null;
}

fn tableIndexNumber(lua: *Lua, table: i32, index: i64) ?f64 {
    defer lua.pop(1);
    if (lua.getIndexRaw(table, index) != .number) return null;
    return lua.toNumber(-1) catch null;
}

/// The integer part of `value` (toward zero), or null for NaN, an infinity or
/// a value no i64 holds. `@intFromFloat` panics on those in a Debug build and
/// is undefined in a release one, and a script picks the number: every float
/// a binding turns into an integer goes through here.
pub fn intPart(value: f64) ?i64 {
    if (!std.math.isFinite(value)) return null;
    const whole = @trunc(value);
    // 2^63 is exact in an f64: at or past it, or below -2^63, no i64 holds it.
    if (whole >= 0x1p63 or whole < -0x1p63) return null;
    return @intFromFloat(whole);
}

/// The number at `index` as an integer: a Lua integer as it is, a float
/// through `intPart`; null for anything else.
fn intAt(lua: *Lua, index: i32) ?i64 {
    if (lua.typeOf(index) != .number) return null;
    if (lua.isInteger(index)) return lua.toInteger(index) catch null;
    return intPart(lua.toNumber(index) catch return null);
}

// ─── zigame.* ───────────────────────────────────────────────────────────────

fn luaLog(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const count = lua.getTop();
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var index: i32 = 1;
    while (index <= count) : (index += 1) {
        if (index != 1) writer.writeByte(' ') catch break;
        writer.writeAll(lua.toStringEx(index)) catch break;
    }
    const source = if (self.current) |instance| instance.path else "script";
    log.info("{s}: {s}", .{ source, writer.buffered() });
    return 0;
}

fn luaAfter(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.after");
    return registerTimer(lua, false);
}

fn luaEvery(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.every");
    return registerTimer(lua, true);
}

fn registerTimer(lua: *Lua, comptime repeating: bool) i32 {
    const self = ScriptRuntime.fromState(lua);
    const instance = currentInstance(self, lua);
    const seconds = lua.checkNumber(1);
    lua.checkType(2, .function);
    if (!std.math.isFinite(seconds) or seconds < 0) {
        raise(lua, "the delay must be a positive number of seconds", .{});
    }
    if (repeating and seconds <= 0) {
        raise(lua, "zigame.every needs an interval greater than zero", .{});
    }
    lua.pushValue(2);
    const fn_ref = takeRefOn(lua);
    const delay: f32 = @floatCast(seconds);
    const id = self.addTimer(instance, fn_ref, delay, if (repeating) delay else 0) catch {
        self.dropRef(fn_ref);
        raise(lua, "out of memory registering a timer", .{});
    };
    pushHandle(self, lua, id);
    return 1;
}

fn luaCancel(lua: *Lua) i32 {
    refuseReadOnly(lua, "cancel");
    const self = ScriptRuntime.fromState(lua);
    const id = handleId(lua, 1);
    lua.pushBoolean(self.cancelHandle(id));
    return 1;
}

fn luaSpawn(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.spawn");
    const self = ScriptRuntime.fromState(lua);
    const instance = currentInstance(self, lua);
    lua.checkType(1, .function);
    const thread = lua.newThread();
    const thread_ref = takeRefOn(lua);
    lua.pushValue(1);
    lua.xMove(thread, 1);
    const id = self.addCoroutine(instance, thread, thread_ref) catch {
        self.dropRef(thread_ref);
        raise(lua, "out of memory starting a coroutine", .{});
    };
    pushHandle(self, lua, id);
    return 1;
}

fn luaWait(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const seconds = lua.checkNumber(1);
    if (!std.math.isFinite(seconds) or seconds < 0) {
        raise(lua, "zigame.wait needs a positive number of seconds", .{});
    }
    if (!self.coroutineWaiting(lua, @floatCast(seconds))) {
        raise(lua, "zigame.wait only works inside zigame.spawn", .{});
    }
    return lua.yield(0);
}

/// `zigame.fields { speed = { 5, min = 0, max = 20, desc = "..." } }` — the
/// declaration a script makes at its top level. The engine has usually read it
/// from the file already (without running a line of it: `script_fields.Table`),
/// so the call is a no-op that exists to make the declaration part of the
/// language rather than a comment convention. Declaring twice, or declaring
/// from a script the engine could not read, records it now.
fn luaFields(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.checkType(1, .table);
    const instance = self.current orelse return 0;
    // The file's declaration is the truth; this only fills a gap.
    _ = self.fields.get(instance.path);
    return 0;
}

fn luaEmit(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.emit");
    const self = ScriptRuntime.fromState(lua);
    const name = lua.checkString(1);
    var payload_ref: i32 = zlua.no_ref;
    if (!lua.isNoneOrNil(2)) {
        lua.pushValue(2);
        payload_ref = takeRefOn(lua);
    }
    self.queueEvent(name, payload_ref) catch {
        self.dropRef(payload_ref);
        raise(lua, "out of memory queueing an event", .{});
    };
    // The same event reaches the ENGINE bus, so a `custom` reaction row can
    // answer a script's `zigame.emit` (and the trace shows one event, not two:
    // `from_script` stops the forwarder handing it back to Lua).
    if (self.bus) |bus| {
        var event = game_events.Event{ .kind = .custom, .from_script = true };
        event.setName(name);
        if (self.current) |instance| event.source = instance.entity;
        bus.emitNextFrame(event);
    }
    return 0;
}

fn luaOn(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.on");
    const self = ScriptRuntime.fromState(lua);
    const instance = currentInstance(self, lua);
    const name = lua.checkString(1);
    lua.checkType(2, .function);
    lua.pushValue(2);
    const fn_ref = takeRefOn(lua);
    const id = self.addListener(instance, name, fn_ref) catch {
        self.dropRef(fn_ref);
        raise(lua, "out of memory registering a listener", .{});
    };
    self.listeners.items[self.listeners.items.len - 1].predicted = asksForGuesses(lua, 3);
    pushHandle(self, lua, id);
    return 1;
}

/// `{ predicted = true }`. Whatever else a script passes there is ignored, as
/// it was before this meant anything: nothing of it runs or raises.
fn asksForGuesses(lua: *Lua, index: i32) bool {
    if (lua.isNoneOrNil(index) or lua.typeOf(index) != .table) return false;
    _ = lua.pushString("predicted");
    const found = lua.getTableRaw(index);
    defer lua.pop(1);
    return found == .boolean and lua.toBoolean(-1);
}

// ─── zigame.world.* ─────────────────────────────────────────────────────────

fn luaWorldFind(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const name = lua.checkString(1);
    var iter = self.world.entityIterator();
    while (iter.next()) |entity| {
        const current = self.world.getName(entity) orelse continue;
        if (!std.mem.eql(u8, current, name)) continue;
        pushEntityHandle(self, lua, entity);
        return 1;
    }
    lua.pushNil();
    return 1;
}

fn luaWorldSpawn(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.world.spawn");
    const self = ScriptRuntime.fromState(lua);
    const entity = blk: {
        if (lua.isNoneOrNil(1)) {
            break :blk self.world.createEntity() catch raise(lua, "cannot create an entity", .{});
        }
        const name = lua.checkString(1);
        break :blk self.world.createNamedEntity(name) catch raise(lua, "cannot create an entity", .{});
    };
    if (self.current) |instance| {
        if (self.world_hook) |hook| hook.claimLike(hook.ctx, entity, instance.entity);
    }
    pushEntityHandle(self, lua, entity);
    return 1;
}

/// `zigame.world.get(id)` -> entity handle if alive, else nil.
fn luaWorldGet(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const raw = lua.checkInteger(1);
    const id = std.math.cast(Entity, raw) orelse {
        lua.pushNil();
        return 1;
    };
    if (!self.world.isAlive(id)) {
        lua.pushNil();
        return 1;
    }
    pushEntityHandle(self, lua, id);
    return 1;
}

/// `zigame.world.find_by_tag(tag)` -> array of entity handles carrying `Tag == tag`.
fn luaWorldFindByTag(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const wanted = lua.checkString(1);
    lua.newTable();
    var out_idx: i64 = 1;
    var iter = self.world.entityIterator();
    while (iter.next()) |entity| {
        const tag = self.world.getComponent(entity, core.components.Tag) orelse continue;
        if (!std.mem.eql(u8, tag.slice(), wanted)) continue;
        pushEntityHandle(self, lua, entity);
        lua.setIndexRaw(-2, out_idx);
        out_idx += 1;
    }
    return 1;
}

/// `zigame.world.find_with(component_name)` -> array of entity handles carrying that component.
fn luaWorldFindWith(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const meta = metaArg(self, lua, 1);
    lua.newTable();
    var out_idx: i64 = 1;
    var iter = self.world.entityIterator();
    while (iter.next()) |entity| {
        if (!self.world.hasComponentByMeta(entity, meta)) continue;
        pushEntityHandle(self, lua, entity);
        lua.setIndexRaw(-2, out_idx);
        out_idx += 1;
    }
    return 1;
}

/// `zigame.world.find_in_radius(center, radius [, component_or_tag])` -> array of
/// entity handles within `radius` metres of `center`, sorted nearest-first.
fn luaWorldFindInRadius(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const center = vec3Arg(lua, 1);
    const radius_idx: i32 = if (lua.typeOf(1) == .number) 4 else 2;
    const filter_idx: i32 = radius_idx + 1;
    const radius: f32 = @floatCast(lua.checkNumber(radius_idx));
    if (!(radius >= 0) or !std.math.isFinite(radius)) {
        lua.newTable();
        return 1;
    }
    const filter_str: ?[]const u8 = if (lua.isNoneOrNil(filter_idx)) null else lua.checkString(filter_idx);
    const filter_meta: ?*const ComponentMeta = if (filter_str) |s| old_lua.hearing(lua, core.ecs.ComponentRegistry.getMetaByName, .{ self.registry, s }) else null;

    var found: Found = .{ .runtime = self, .near = .empty };
    const searched = findInRadius(self, center, radius * radius, filter_str, filter_meta, &found.near);
    const handover = Handover.from(lua, &found, pushFound);
    found.near.deinit(self.allocator);
    searched catch raise(lua, "out of memory", .{});
    return handover.results(lua);
}

/// `luaWorldFindInRadius`'s answer until it is Lua's.
const Found = struct {
    runtime: *ScriptRuntime,
    near: std.ArrayList(Near),

    /// An entity and its squared distance.
    const Near = struct { entity: Entity, dist2: f32 };
};

fn pushFound(lua: *Lua, found: *const Found) i32 {
    lua.createTable(@intCast(found.near.items.len), 0);
    for (found.near.items, 1..) |item, idx| {
        pushEntityHandle(found.runtime, lua, item.entity);
        lua.setIndexRaw(-2, @intCast(idx));
    }
    return 1;
}

/// The entities within the root of `r2` of `center`, the nearest first.
fn findInRadius(self: *ScriptRuntime, center: core.math.Vec, r2: f32, filter_str: ?[]const u8, filter_meta: ?*const ComponentMeta, found: *std.ArrayList(Found.Near)) error{OutOfMemory}!void {
    var iter = self.world.entityIterator();
    while (iter.next()) |entity| {
        if (self.world.getComponent(entity, core.Transform) == null and self.world.getParent(entity) == null) continue;
        if (filter_str) |fs| {
            if (filter_meta) |meta| {
                if (!self.world.hasComponentByMeta(entity, meta)) continue;
            } else {
                const tag = self.world.getComponent(entity, core.components.Tag) orelse continue;
                if (!std.mem.eql(u8, tag.slice(), fs)) continue;
            }
        }
        const pos = core.world_matrices.transformOf(self.world, entity).position;
        const dx = pos[0] - center[0];
        const dy = pos[1] - center[1];
        const dz = pos[2] - center[2];
        const d2 = dx * dx + dy * dy + dz * dz;
        if (d2 <= r2) try found.append(self.allocator, .{ .entity = entity, .dist2 = d2 });
    }
    std.mem.sort(Found.Near, found.items, {}, struct {
        fn less(_: void, a: Found.Near, b: Found.Near) bool {
            if (a.dist2 != b.dist2) return a.dist2 < b.dist2;
            return a.entity < b.entity;
        }
    }.less);
}

/// `zigame.world.spawn_prefab(path [, pos [, name]])` -> root entity handle or nil.
fn luaWorldSpawnPrefab(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.world.spawn_prefab");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.world_hook orelse {
        lua.pushNil();
        return 1;
    };
    const path = lua.checkString(1);
    var pos: ?[3]f32 = null;
    var name_idx: i32 = 2;
    if (!lua.isNoneOrNil(2) and (lua.typeOf(2) == .table or lua.typeOf(2) == .number)) {
        const v = vec3Arg(lua, 2);
        pos = .{ v[0], v[1], v[2] };
        name_idx = if (lua.typeOf(2) == .number) 5 else 3;
    }
    const name: ?[]const u8 = if (lua.isNoneOrNil(name_idx)) null else lua.checkString(name_idx);
    const caller: ?Entity = if (self.current) |inst| inst.entity else null;
    const root = hook.spawnPrefab(hook.ctx, path, pos, name, caller) orelse {
        lua.pushNil();
        return 1;
    };
    pushEntityHandle(self, lua, root);
    return 1;
}

/// `zigame.require(path)` — load and cache a sandboxed project-relative Lua module.
fn luaRequire(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const raw_name = lua.checkString(1);
    if (raw_name.len == 0 or raw_name.len > runtime_mod.max_module_name) {
        raise(lua, "zigame.require: invalid module path \"{s}\"", .{raw_name});
    }
    // Resolve candidate paths (`path`, `path.lua`, `scripts/path.lua`) inside
    // project root. `readScript` reads only `.lua` files, and none through a
    // symbolic link (docs/SCRIPTING.md -> "The sandbox").
    var cand_bufs: [2][runtime_mod.max_module_path]u8 = undefined;
    var candidates: [3][]const u8 = undefined;
    var candidate_count: usize = 0;
    candidates[candidate_count] = raw_name;
    candidate_count += 1;
    if (!std.mem.endsWith(u8, raw_name, ".lua")) {
        if (std.fmt.bufPrint(&cand_bufs[0], "{s}.lua", .{raw_name})) |c1| {
            candidates[candidate_count] = c1;
            candidate_count += 1;
        } else |_| {}
        if (std.fmt.bufPrint(&cand_bufs[1], "scripts/{s}.lua", .{raw_name})) |c2| {
            candidates[candidate_count] = c2;
            candidate_count += 1;
        } else |_| {}
    }
    pushRefOn(lua, self.modules_ref);
    const modules_idx = lua.getTop();
    var resolved_buf: [runtime_mod.max_module_path]u8 = undefined;
    var resolved_len: usize = 0;
    var source: ?[]u8 = null;
    var through_link = false;
    for (candidates[0..candidate_count]) |candidate| {
        // Lua's own copy of the name comes first: making it can raise, and a
        // file read before it would be lost.
        _ = lua.pushString(candidate);
        // A module that is loaded is given back without a look at its file: a
        // `require` inside `on_update` comes here in every step.
        lua.pushValue(-1);
        if (lua.getTableRaw(modules_idx) != .nil) return 1;
        lua.pop(1);
        if (self.readScript(candidate)) |bytes| {
            source = bytes;
            @memcpy(resolved_buf[0..candidate.len], candidate);
            resolved_len = candidate.len;
            break;
        } else |err| {
            lua.pop(1);
            if (err == error.ScriptThroughSymlink) through_link = true;
        }
    }
    const bytes = source orelse if (through_link)
        raise(lua, "zigame.require: \"{s}\" is reached through a symbolic link, which a script may not follow", .{raw_name})
    else
        raise(lua, "zigame.require: module \"{s}\" not found", .{raw_name});
    const key = resolved_buf[0..resolved_len];

    lua.pop(1); // its name

    // Cycle check.
    for (0..self.require_depth) |d| {
        if (std.mem.eql(u8, self.require_stack[d][0..self.require_lens[d]], key)) {
            self.allocator.free(bytes);
            raise(lua, "zigame.require: circular dependency on \"{s}\"", .{key});
        }
    }
    if (self.require_depth >= self.require_stack.len) {
        self.allocator.free(bytes);
        raise(lua, "zigame.require: nesting limit exceeded loading \"{s}\"", .{key});
    }

    var chunk_buf: [160]u8 = undefined;
    const chunk_name: [:0]const u8 = std.mem.printSentinel(&chunk_buf, "@{s}", .{key}, 0) catch "@module";
    const load_ok = blk: {
        lua.loadBuffer(bytes, chunk_name, .text) catch break :blk false;
        break :blk true;
    };
    self.allocator.free(bytes);
    if (!load_ok) lua.raiseError();

    // Give the module a fresh environment inheriting `self.base_ref`.
    lua.newTable();
    pushRefOn(lua, self.env_meta_ref);
    lua.setMetatable(-2);
    _ = lua.setUpvalue(-2, 1) catch {};

    // Being loaded, from here to the end of its run and no further: an error
    // above would leave it on the list, and every later `require` of it would
    // be told of a circle.
    @memcpy(self.require_stack[self.require_depth][0..key.len], key);
    self.require_lens[self.require_depth] = @intCast(key.len);
    self.require_depth += 1;
    lua.protectedCall(.{ .args = 0, .results = 1 }) catch {
        self.require_depth -= 1;
        lua.raiseError();
    };
    self.require_depth -= 1;

    if (lua.typeOf(-1) == .nil) {
        lua.pop(1);
        lua.pushBoolean(true);
    }
    // Store in module cache and return.
    _ = lua.pushString(key);
    lua.pushValue(-2);
    lua.setTableRaw(modules_idx);
    lua.remove(modules_idx);
    return 1;
}

fn luaWorldDestroy(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.world.destroy");
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const was_alive = self.world.isAlive(entity);
    self.world.destroyEntity(entity);
    lua.pushBoolean(was_alive);
    return 1;
}

fn luaWorldEntities(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.newTable();
    var iter = self.world.entityIterator();
    var index: i64 = 1;
    while (iter.next()) |entity| {
        pushEntityHandle(self, lua, entity);
        lua.setIndexRaw(-2, index);
        index += 1;
    }
    return 1;
}

// ─── zigame.world.get_many / set_many ───────────────────────────────────────

/// **One field of many entities in one call** (docs/SCRIPTING.md → "Many
/// entities in one call"). `get_many(entities, component, field [, out…])`
/// answers one array per lane: a number or boolean field one, a vector its
/// x, y, z (and w, or a colour's r, g, b, a); `set_many(entities, component,
/// field, lane…)` takes them back, a nil lane keeping that lane. `entities`
/// is an array of handles or plain ids. A script that moves ten thousand
/// sprites crosses into the engine once, not ten thousand times.
///
/// Everything is read RAW (no metamethod runs, so no script code) into a
/// userdata the call made first — Lua's to collect, so an error leaks
/// nothing — and checked before anything is written: a rejected `set_many`
/// writes nothing, as a rejected `set` does. Then the store is written in
/// place; no Lua runs between the read and the write.
///
/// These loops run in C, where the instruction budget counts nothing, so
/// they are bounded by the list itself: the scratch for `#entities` entries
/// is allocated under the memory cap before they start (a crafted `#` past
/// it is `not enough memory`), and they stop at the first entry that is not
/// an entity with the component.
const Batch = struct {
    meta: *const ComponentMeta,
    descriptor: *const FieldDescriptor,
    /// Values per entity: 1 for a number or a boolean, 2-4 for a vector.
    lanes: usize,
    count: usize,
    entities: []Entity,
    /// `count * lanes` values, entity by entity: a float or vector lane as
    /// f64 bits, an int field as i64 bits, a boolean as 0 or 1.
    values: []u64,
    /// How many arguments the script passed (the call pushes past them).
    args: i32,

    const list_index = 1;
    const first_lane_index = 4;

    /// The stack index of the array for lane `lane`, or null when the script
    /// passed none there (a nil counts as none).
    fn laneArgument(batch: *const Batch, lua: *Lua, lane: usize) ?i32 {
        const index: i32 = @intCast(first_lane_index + lane);
        if (index > batch.args or lua.isNoneOrNil(index)) return null;
        return index;
    }

    /// Check the arguments, make the scratch userdata (left on the stack)
    /// and read every entity id out of the list.
    fn begin(self: *ScriptRuntime, lua: *Lua, comptime what: []const u8) Batch {
        const args = lua.getTop();
        lua.checkType(list_index, .table);
        const meta = metaArg(self, lua, 2);
        const field_name = lua.checkString(3);
        const descriptor = fieldNamed(lua, meta, field_name) orelse {
            if (meta.rowTable(field_name) != null) {
                raise(lua, what ++ ": {s}.{s} is a row table: read it with entity:get and write it whole with entity:set", .{ meta.name, field_name });
            }
            raise(lua, what ++ ": {s} has no field \"{s}\"", .{ meta.name, field_name });
        };
        const lanes: usize = switch (descriptor.field_type) {
            .float, .int, .bool => 1,
            .vec2, .vec3, .vec4, .color => descriptor.field_type.lanes(),
            .string, .enum_field, .entity => raise(
                lua,
                what ++ ": {s}.{s} is {s}; get_many and set_many move numbers, booleans and vectors (use entity:get and entity:set for it)",
                .{ meta.name, descriptor.name, switch (descriptor.field_type) {
                    .string => "a string",
                    .enum_field => "an enum",
                    else => "an entity",
                } },
            ),
        };
        const count = lua.lenRaw(list_index);
        lua.checkStackErr(8, "zigame.world: stack overflow");
        // The last two calls that may allocate, and so run a collection and
        // with it a `__gc` finaliser (script code): from here on nothing
        // does until the values are copied out or written.
        _ = lua.pushString("id");
        const id_key = lua.getTop();
        // One allocation for both arrays: the values first, for alignment.
        const entity_words = (count * @sizeOf(Entity) + 7) / 8;
        const scratch = lua.newUserdataSlice(u64, @max(count * lanes + entity_words, 1), 0);
        const batch: Batch = .{
            .meta = meta,
            .descriptor = descriptor,
            .lanes = lanes,
            .count = count,
            .entities = @as([*]Entity, @ptrCast(scratch[count * lanes ..].ptr))[0..count],
            .values = scratch[0 .. count * lanes],
            .args = args,
        };
        const store = self.world.getStore(meta.type_id);
        for (batch.entities, 0..) |*slot, index| {
            const entity = listEntity(lua, id_key, index + 1, what);
            const present = if (store) |found| found.has(entity) else false;
            if (!present) raise(lua, what ++ ": entities[{d}] (entity {d}) has no {s}", .{ index + 1, entity, meta.name });
            slot.* = entity;
        }
        return batch;
    }

    /// `entities[position]` as an entity id: a number, or a table's raw `id`.
    fn listEntity(lua: *Lua, id_key: i32, position: usize, comptime what: []const u8) Entity {
        defer lua.pop(1);
        const raw: ?i64 = switch (lua.getIndexRaw(list_index, @intCast(position))) {
            .number => lua.toInteger(-1) catch null,
            .table => blk: {
                lua.pushValue(id_key);
                defer lua.pop(1);
                break :blk if (lua.getTableRaw(-2) == .number) lua.toInteger(-1) catch null else null;
            },
            else => null,
        };
        if (raw) |id| {
            if (std.math.cast(Entity, id)) |entity| return entity;
        }
        raise(lua, what ++ ": entities[{d}] is not an entity (got {s})", .{ position, lua.typeNameIndex(-1) });
    }

    /// The name of lane `lane` in a message: x/y/z/w, r/g/b/a for a colour.
    fn laneName(batch: *const Batch, lane: usize) []const u8 {
        if (batch.lanes == 1) return "";
        return if (batch.descriptor.field_type == .color) color_keys[lane] else axis_keys[lane];
    }
};

/// `zigame.world.get_many(entities, component, field [, out…])` -> one array
/// per lane. With `out` arrays the values go into them (elements 1 to
/// #entities; the rest are left as they were) and they are what comes back,
/// so a script that reads every step need not make new tables every step.
fn luaWorldGetMany(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const batch = Batch.begin(self, lua, "zigame.world.get_many");
    // Copy every value out before the first table is made: making one may
    // run a `__gc` finaliser, which is script code that may change the world.
    const store = self.world.getStore(batch.meta.type_id);
    for (batch.entities, 0..) |entity, index| {
        const ptr = store.?.getPtr(entity).?;
        const row = batch.values[index * batch.lanes ..][0..batch.lanes];
        switch (batch.descriptor.field_type) {
            .float => row[0] = @bitCast(field_access.readFloat(ptr, batch.descriptor)),
            .int => row[0] = @bitCast(field_access.readInt(ptr, batch.descriptor)),
            .bool => row[0] = @intFromBool(field_access.readBool(ptr, batch.descriptor)),
            else => {
                const lanes = field_access.readLanes(ptr, batch.descriptor);
                for (row, 0..) |*value, lane| value.* = @bitCast(@as(f64, lanes[lane]));
            },
        }
    }
    for (0..batch.lanes) |lane| {
        const out = batch.laneArgument(lua, lane);
        if (out != null and lua.typeOf(out.?) == .table) {
            lua.pushValue(out.?);
        } else lua.createTable(@intCast(@min(batch.count, std.math.maxInt(i32))), 0);
        for (0..batch.count) |index| {
            const bits = batch.values[index * batch.lanes + lane];
            switch (batch.descriptor.field_type) {
                .int => lua.pushInteger(@bitCast(bits)),
                .bool => lua.pushBoolean(bits != 0),
                else => lua.pushNumber(@bitCast(bits)),
            }
            lua.setIndexRaw(-2, @intCast(index + 1));
        }
    }
    return @intCast(batch.lanes);
}

/// `zigame.world.set_many(entities, component, field, lane…)`: lane arrays
/// as `get_many` answers them; a nil (or missing) lane keeps that lane, and
/// a number or boolean field takes its one array. Each value is checked as
/// `set` checks it — a number field's range, an int's whole number, a
/// boolean strictly true or false — and the first wrong one is an error
/// naming the array and the index, with nothing written.
fn luaWorldSetMany(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.world.set_many");
    const what = "zigame.world.set_many";
    const self = ScriptRuntime.fromState(lua);
    const batch = Batch.begin(self, lua, what);
    const meta = batch.meta;
    const descriptor = batch.descriptor;
    var given: [4]bool = @splat(false);
    for (0..batch.lanes) |lane| {
        const argument = batch.laneArgument(lua, lane) orelse continue;
        switch (lua.typeOf(argument)) {
            .table => given[lane] = true,
            else => raise(lua, what ++ ": the {s} values must be an array (got {s})", .{
                if (batch.lanes == 1) "field's" else batch.laneName(lane),
                lua.typeNameIndex(argument),
            }),
        }
        for (0..batch.count) |index| {
            defer lua.pop(1);
            const kind = lua.getIndexRaw(argument, @intCast(index + 1));
            const slot = &batch.values[index * batch.lanes + lane];
            switch (descriptor.field_type) {
                .bool => {
                    if (kind != .boolean) raise(lua, what ++ ": {s}.{s}[{d}] must be true or false (got {s})", .{ meta.name, descriptor.name, index + 1, lua.typeNameIndex(-1) });
                    slot.* = @intFromBool(lua.toBoolean(-1));
                },
                .float, .int => {
                    if (kind != .number) raise(lua, what ++ ": {s}.{s}[{d}] must be a number (got {s})", .{ meta.name, descriptor.name, index + 1, lua.typeNameIndex(-1) });
                    const number = lua.toNumber(-1) catch unreachable;
                    if (descriptor.field_type == .int) {
                        slot.* = @bitCast(batchInt(lua, what, meta, descriptor, index + 1, number));
                    } else {
                        batchRange(lua, what, meta, descriptor, index + 1, number);
                        slot.* = @bitCast(number);
                    }
                },
                else => {
                    if (kind != .number) raise(lua, what ++ ": {s}.{s} {s}[{d}] must be a number (got {s})", .{ meta.name, descriptor.name, batch.laneName(lane), index + 1, lua.typeNameIndex(-1) });
                    const number = lua.toNumber(-1) catch unreachable;
                    if (descriptor.bounded_lanes) batchRange(lua, what, meta, descriptor, index + 1, number);
                    slot.* = @bitCast(number);
                },
            }
        }
    }
    if (std.mem.indexOfScalar(bool, given[0..batch.lanes], true) == null) {
        raise(lua, what ++ ": give an array of values for {s}.{s}", .{ meta.name, descriptor.name });
    }
    // Every value is good: write them all. Nothing above ran script code, so
    // the store and every entity in it are as `begin` found them.
    const store = self.world.getStore(meta.type_id) orelse return 0;
    for (batch.entities, 0..) |entity, index| {
        const ptr = self.world.getInStoreMut(store, entity).?;
        const row = batch.values[index * batch.lanes ..][0..batch.lanes];
        switch (descriptor.field_type) {
            .float => field_access.writeFloat(ptr, descriptor, @bitCast(row[0])),
            .int => field_access.writeInt(ptr, descriptor, @bitCast(row[0])) catch unreachable,
            .bool => field_access.writeBool(ptr, descriptor, row[0] != 0),
            else => {
                var lanes = field_access.readLanes(ptr, descriptor);
                for (row, 0..) |value, lane| {
                    if (given[lane]) lanes[lane] = @floatCast(@as(f64, @bitCast(value)));
                }
                field_access.writeLanes(ptr, descriptor, lanes);
            },
        }
    }
    return 0;
}

/// `checkRange` with the array index in the message.
fn batchRange(lua: *Lua, comptime what: []const u8, meta: *const ComponentMeta, descriptor: *const FieldDescriptor, position: usize, number: f64) void {
    if (!std.math.isFinite(number)) {
        raise(lua, what ++ ": {s}.{s}[{d}] must be a finite number", .{ meta.name, descriptor.name, position });
    }
    if (number < descriptor.min or number > descriptor.max) {
        raise(lua, what ++ ": {s}.{s}[{d}] must be between {d} and {d} (got {d})", .{ meta.name, descriptor.name, position, descriptor.min, descriptor.max, number });
    }
}

/// `checkedInt` with the array index in the message.
fn batchInt(lua: *Lua, comptime what: []const u8, meta: *const ComponentMeta, descriptor: *const FieldDescriptor, position: usize, number: f64) i64 {
    if (!std.math.isFinite(number) or @floor(number) != number) {
        raise(lua, what ++ ": {s}.{s}[{d}] must be a whole number", .{ meta.name, descriptor.name, position });
    }
    batchRange(lua, what, meta, descriptor, position, number);
    const i64_limit: f64 = 9223372036854775808.0; // 2^63
    if (number < i64_limit and number >= -i64_limit) {
        const integer: i64 = @intFromFloat(number);
        var scratch: [8]u8 = @splat(0);
        var probe = descriptor.*;
        probe.offset = 0;
        if (field_access.writeInt(&scratch, &probe, integer)) |_| return integer else |_| {}
    }
    raise(lua, what ++ ": {s}.{s}[{d}]: {d} does not fit a {d}-bit integer", .{ meta.name, descriptor.name, position, number, descriptor.size * 8 });
}

// ─── zigame.input.* ─────────────────────────────────────────────────────────

/// `zigame.input.action(name)` — is this ACTION down? The vocabulary a game is
/// written in (docs/PROJECT_FORMAT.md -> "Input map"): a project rebinds the
/// keys, sticks and buttons behind it and the script never changes.
fn luaInputAction(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.pushBoolean(self.input.actionDown(lua.checkString(1)));
    return 1;
}

/// `down`, `pressed` and `released` answer for an ACTION first and a raw key
/// second, so `pressed("jump")` and the older `pressed("Space")` both work. The
/// key spelling is deprecated: `zigame check` names a script that uses one.
fn luaInputDown(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const name = lua.checkString(1);
    if (self.input.hasAction(name)) {
        lua.pushBoolean(self.input.actionDown(name));
    } else {
        lua.pushBoolean(self.input.isDown(name));
    }
    return 1;
}

fn luaInputPressed(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const name = lua.checkString(1);
    if (self.input.hasAction(name)) {
        lua.pushBoolean(self.input.actionPressed(name));
    } else {
        lua.pushBoolean(self.input.pressed(name));
    }
    return 1;
}

fn luaInputReleased(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const name = lua.checkString(1);
    if (self.input.hasAction(name)) {
        lua.pushBoolean(self.input.actionReleased(name));
    } else {
        lua.pushBoolean(self.input.released(name));
    }
    return 1;
}

fn luaInputAxis(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.pushNumber(self.input.axis(lua.checkString(1)));
    return 1;
}

/// `zigame.input.mouse_pos()` -> `{ x, y }` in physical viewport pixels.
fn luaInputMousePos(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.createTable(0, 2);
    lua.pushNumber(self.input.axis("MouseX"));
    lua.setField(-2, "x");
    lua.pushNumber(self.input.axis("MouseY"));
    lua.setField(-2, "y");
    return 1;
}

/// `zigame.input.mouse_delta()` -> `{ x, y }` raw mouse delta for this frame.
fn luaInputMouseDelta(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.createTable(0, 2);
    lua.pushNumber(self.input.axis("mousedx"));
    lua.setField(-2, "x");
    lua.pushNumber(self.input.axis("mousedy"));
    lua.setField(-2, "y");
    return 1;
}

/// `zigame.input.mouse_wheel()` -> vertical scroll delta for this frame.
fn luaInputMouseWheel(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.pushNumber(self.input.axis("MouseWheel"));
    return 1;
}

/// `zigame.input.set_cursor_locked(bool)` — lock/unlock relative mouse capture.
fn luaInputSetCursorLocked(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.input.set_cursor_locked");
    const self = ScriptRuntime.fromState(lua);
    const locked = lua.toBoolean(1);
    if (self.viewport_hook) |hook| hook.setCursorLocked(hook.ctx, locked);
    return 0;
}

/// `zigame.input.set_cursor_visible(bool)` — show/hide the OS pointer cursor.
fn luaInputSetCursorVisible(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.input.set_cursor_visible");
    const self = ScriptRuntime.fromState(lua);
    const visible = lua.toBoolean(1);
    if (self.viewport_hook) |hook| hook.setCursorVisible(hook.ctx, visible);
    return 0;
}

// ─── zigame.input.player(n) ─────────────────────────────────────────────────
//
// One read-only table per player slot (docs/NETWORKING.md → "Players"), made
// once at install and handed out by `player(n)`, so a script asking every frame
// allocates nothing. Each method carries its slot as an upvalue and reads that
// slot's snapshot; `p.pressed("jump")` and `p:pressed("jump")` both work, so a
// person who writes the table as an object is not wrong.

const input_snapshot = @import("input.zig");

/// Upvalue 1 of every player method: the slot number.
const player_slot_upvalue = 1;

/// Install `player` on the `zigame.input` table at the top of the stack, with
/// the `max_players` tables it answers kept in the registry
/// (`ScriptRuntime.players_ref`): a script runs in its own environment, where
/// no global would find them.
fn installPlayerTables(self: *ScriptRuntime) void {
    const lua = self.lua;
    lua.createTable(input_snapshot.max_players, 0);
    var slot: u8 = 1;
    while (slot <= input_snapshot.max_players) : (slot += 1) {
        lua.createTable(0, 7 + context_functions.len + pad_bindings.functions.len);
        lua.pushInteger(slot);
        lua.setField(-2, "slot");
        setPlayerFn(lua, "action", luaPlayerAction, slot);
        setPlayerFn(lua, "down", luaPlayerDown, slot);
        setPlayerFn(lua, "pressed", luaPlayerPressed, slot);
        setPlayerFn(lua, "released", luaPlayerReleased, slot);
        setPlayerFn(lua, "axis", luaPlayerAxis, slot);
        setPlayerFn(lua, "rumble", luaPlayerRumble, slot);
        inline for (context_functions) |entry| setPlayerFn(lua, entry[0], entry[1], slot);
        inline for (pad_bindings.functions) |entry| setPlayerFn(lua, entry[0], entry[1], slot);
        pushReadOnlyProxy(lua);
        lua.setIndex(-2, slot);
    }
    self.players_ref = self.takeRef();
    setFn(lua, "player", luaInputPlayer);
}

fn setPlayerFn(lua: *Lua, name: [:0]const u8, comptime function: anytype, slot: u8) void {
    lua.pushInteger(slot);
    lua.pushClosure(zlua.wrap(function), 1);
    lua.setField(-2, name);
}

/// `zigame.input.player(n)` — the input of player slot `n` (1 is `zigame.input`
/// itself, seen through the same methods). A slot outside 1 … `max_players` is
/// a script error naming the range.
fn luaInputPlayer(lua: *Lua) i32 {
    const slot = lua.checkInteger(1);
    if (slot < 1 or slot > input_snapshot.max_players) raise(lua, "zigame.input.player: a player is 1 to {d}", .{input_snapshot.max_players});
    const self = ScriptRuntime.fromState(lua);
    pushRefOn(lua, self.players_ref);
    _ = lua.getIndex(-1, slot);
    return 1;
}

/// The snapshot a player method reads, from its slot upvalue.
fn playerSnapshot(lua: *Lua) *const input_snapshot.InputSnapshot {
    const self = ScriptRuntime.fromState(lua);
    const raw = lua.toInteger(Lua.upvalueIndex(player_slot_upvalue)) catch 1;
    const slot: u8 = std.math.cast(u8, raw) orelse 1;
    return self.playerInput(slot) orelse &self.input;
}

/// The name argument of a player method: argument 1, or 2 when the method was
/// called with `:` and argument 1 is the player table itself.
fn playerName(lua: *Lua) [:0]const u8 {
    const first = if (lua.typeOf(1) == .table) @as(i32, 2) else @as(i32, 1);
    return lua.checkString(first);
}

fn luaPlayerAction(lua: *Lua) i32 {
    const snapshot = playerSnapshot(lua);
    lua.pushBoolean(snapshot.actionDown(playerName(lua)));
    return 1;
}

fn luaPlayerDown(lua: *Lua) i32 {
    const snapshot = playerSnapshot(lua);
    const name = playerName(lua);
    lua.pushBoolean(if (snapshot.hasAction(name)) snapshot.actionDown(name) else snapshot.isDown(name));
    return 1;
}

fn luaPlayerPressed(lua: *Lua) i32 {
    const snapshot = playerSnapshot(lua);
    const name = playerName(lua);
    lua.pushBoolean(if (snapshot.hasAction(name)) snapshot.actionPressed(name) else snapshot.pressed(name));
    return 1;
}

fn luaPlayerReleased(lua: *Lua) i32 {
    const snapshot = playerSnapshot(lua);
    const name = playerName(lua);
    lua.pushBoolean(if (snapshot.hasAction(name)) snapshot.actionReleased(name) else snapshot.released(name));
    return 1;
}

fn luaPlayerAxis(lua: *Lua) i32 {
    const snapshot = playerSnapshot(lua);
    lua.pushNumber(snapshot.axis(playerName(lua)));
    return 1;
}

// ─── Contexts (docs/SCRIPTING.md -> "Input") ────────────────────────────────

/// On `zigame.input` for player 1, and on each `player(n)`.
const context_functions = .{
    .{ "enter_context", luaEnterContext },
    .{ "leave_context", luaLeaveContext },
    .{ "in_context", luaInContext },
    .{ "contexts", luaContexts },
};

/// `zigame.input.enter_context(name)` — turn a context of the input map on:
/// from the next step its actions have their buttons. An unknown name is a
/// script error naming the ones there are.
fn luaEnterContext(lua: *Lua) i32 {
    return switchContext(lua, "enter_context", true);
}

/// `zigame.input.leave_context(name)` — turn it off again.
fn luaLeaveContext(lua: *Lua) i32 {
    return switchContext(lua, "leave_context", false);
}

fn switchContext(lua: *Lua, comptime what: []const u8, on: bool) i32 {
    refuseReadOnly(lua, "zigame.input." ++ what);
    const self = ScriptRuntime.fromState(lua);
    const name = playerName(lua);
    _ = contextState(lua, what, name);
    const hook = self.contexts_hook orelse return 0;
    const entity: ?Entity = if (self.current) |instance| instance.entity else null;
    if (!hook.set(hook.ctx, entity, upvalueSlot(lua), name, on)) {
        raise(lua, "zigame.input." ++ what ++ ": nowhere to keep \"{s}\" for player {d}: give them an entity with a PlayerSlot or an InputContext", .{ name, upvalueSlot(lua) });
    }
    return 0;
}

/// `zigame.input.in_context(name)` — whether it is on.
fn luaInContext(lua: *Lua) i32 {
    lua.pushBoolean(contextState(lua, "in_context", playerName(lua)));
    return 1;
}

/// `zigame.input.contexts()` — the names of those that are on, as the project
/// lists them.
fn luaContexts(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.createTable(0, 0);
    const hook = self.contexts_hook orelse return 1;
    var index: usize = 0;
    var count: i32 = 0;
    while (hook.at(hook.ctx, upvalueSlot(lua), index)) |context| : (index += 1) {
        if (!context.on) continue;
        count += 1;
        _ = lua.pushString(context.name);
        lua.setIndex(-2, count);
    }
    return 1;
}

/// Whether context `name` is on for the player of the call. One the input map
/// has not is a script error with the names it has.
fn contextState(lua: *Lua, comptime what: []const u8, name: []const u8) bool {
    const self = ScriptRuntime.fromState(lua);
    var list: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&list);
    if (self.contexts_hook) |hook| {
        var index: usize = 0;
        while (hook.at(hook.ctx, upvalueSlot(lua), index)) |context| : (index += 1) {
            if (std.ascii.eqlIgnoreCase(context.name, name)) return context.on;
            writer.print("{s}{s}", .{ if (index == 0) "" else ", ", context.name }) catch {};
        }
    }
    const known = writer.buffered();
    raise(lua, "zigame.input." ++ what ++ ": input.contexts in project.json has no \"{s}\" (it has {s})", .{ name, if (known.len == 0) "none" else known });
}

/// The player of a player method: its slot upvalue.
pub fn upvalueSlot(lua: *Lua) u8 {
    const raw = lua.toInteger(Lua.upvalueIndex(player_slot_upvalue)) catch 1;
    return std.math.cast(u8, raw) orelse 1;
}

/// `zigame.input.rumble([low [, high [, seconds [, pad]]]])` — shake player 1's
/// controller (docs/SCRIPTING.md -> "Input"). One number drives both motors;
/// missing ones default (0.5, 0.25 s); `pad` picks the Nth controller. A
/// pattern's name in place of the numbers plays it, and a table says any of it
/// by name (`pad_bindings.zig`). A value out of range is a script error naming
/// the rule, never a silent clamp.
///
/// ⚠ **It returns nothing.** Whether a pad was plugged in is the host's
/// business: a script that could read it could branch on it, and then the
/// same replay would play differently on a desk with a controller.
fn luaInputRumble(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.input.rumble");
    return sendRumble(lua, pad_bindings.rumble(lua, 1, true));
}

/// `zigame.input.player(n).rumble([low [, high [, seconds]]])` — shake that
/// player's controllers.
fn luaPlayerRumble(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.input.player(n).rumble");
    const raw = lua.toInteger(Lua.upvalueIndex(player_slot_upvalue)) catch 1;
    var rumble = pad_bindings.rumble(lua, if (pad_bindings.isPlayer(lua)) 2 else 1, false);
    if (rumble.pad == null) rumble.player = std.math.cast(u8, raw) orelse 1;
    return sendRumble(lua, rumble);
}

fn sendRumble(lua: *Lua, rumble: haptics.Rumble) i32 {
    if (rumble.problem()) |problem| raise(lua, "zigame.input.rumble: {s}", .{problem.describe()});
    const self = ScriptRuntime.fromState(lua);
    const hook = self.rumble_hook orelse return 0;
    const entity: ?Entity = if (self.current) |instance| instance.entity else null;
    hook.call(hook.ctx, entity, rumble);
    return 0;
}

// ─── Whose controller is whose (docs/SCRIPTING.md -> "Input") ──────────────

/// `zigame.input.local_players([n])` — how many people play at this machine.
/// With a number, from here on that many do: each controller drives its own.
fn luaInputLocalPlayers(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    if (!lua.isNoneOrNil(1)) {
        refuseReadOnly(lua, "zigame.input.local_players(n)");
        const players = lua.checkInteger(1);
        if (players < 1 or players > action_map.max_local_players) raise(lua, "zigame.input.local_players: 1 to {d} people play at one machine", .{action_map.max_local_players});
        if (self.controllers_hook) |hook| hook.setPlayers(hook.ctx, @intCast(players));
    }
    lua.pushInteger(if (self.controllers_hook) |hook| hook.players(hook.ctx) else 1);
    return 1;
}

/// `zigame.input.controllers()` — every controller there has been, in the order
/// they were plugged in: `{ number, name, player, connected }`.
fn luaInputControllers(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.createTable(0, 0);
    const hook = self.controllers_hook orelse return 1;
    var index: usize = 0;
    while (hook.at(hook.ctx, index)) |row| : (index += 1) {
        lua.createTable(0, 4);
        lua.pushInteger(@intCast(index + 1));
        lua.setField(-2, "number");
        _ = lua.pushString(row.name());
        lua.setField(-2, "name");
        lua.pushInteger(row.player);
        lua.setField(-2, "player");
        lua.pushBoolean(row.connected);
        lua.setField(-2, "connected");
        lua.setIndex(-2, @intCast(index + 1));
    }
    return 1;
}

/// `zigame.input.move_controller(number, player)` — give a controller to another
/// player (0: nobody). False when there is no such controller or player.
fn luaInputMoveController(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.input.move_controller");
    const self = ScriptRuntime.fromState(lua);
    const number = std.math.cast(usize, lua.checkInteger(1)) orelse 0;
    const player = std.math.cast(u8, lua.checkInteger(2)) orelse std.math.maxInt(u8);
    const hook = self.controllers_hook;
    lua.pushBoolean(if (hook) |found| found.move(found.ctx, number, player) else false);
    return 1;
}

/// `zigame.input.seats()` — who holds each player's seat, one row a
/// player from 1: `{ player, device, name, hand }`, `device` 0 the keyboard (and a
/// phone's touch controls) or a controller's number; an empty seat has only
/// `player`. `hand` is set for a hand of a split keyboard (`input.keyboard_hands`),
/// from 1, and `name` is then its label ("Left hand").
fn luaInputSeats(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const hook = self.controllers_hook;
    const players: u8 = if (hook) |found| found.players(found.ctx) else 1;
    lua.createTable(players, 0);
    for (1..@as(usize, players) + 1) |player| {
        lua.createTable(0, 3);
        lua.pushInteger(@intCast(player));
        lua.setField(-2, "player");
        if (hook) |found| {
            if (found.seat(found.ctx, @intCast(player))) |holder| {
                lua.pushInteger(@intCast(holder.device));
                lua.setField(-2, "device");
                _ = lua.pushString(holder.name);
                lua.setField(-2, "name");
                // A hand of a split keyboard: its place in `input.keyboard_hands`.
                if (holder.hand != 0) {
                    lua.pushInteger(holder.hand);
                    lua.setField(-2, "hand");
                }
            }
        }
        lua.setIndex(-2, @intCast(player));
    }
    return 1;
}

/// `zigame.input.joining()` — the join screen is up: the seats are being
/// picked and no player's input reaches the game.
fn luaInputJoining(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.pushBoolean(if (self.controllers_hook) |hook| hook.joining(hook.ctx) else false);
    return 1;
}

/// `zigame.input.join()` — put the join screen up now, every seat empty (a
/// title screen's "Pick seats again"). False with one player or in a network
/// match. `players_joined` fires when it ends.
fn luaInputJoin(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.input.join");
    const self = ScriptRuntime.fromState(lua);
    lua.pushBoolean(if (self.controllers_hook) |hook| hook.join(hook.ctx) else false);
    return 1;
}

/// `zigame.input.leave(player)` — that player goes (a pause menu's "Leave
/// game"): what drove them is nobody's until a press on it joins again. False
/// when nobody was there, with one player and in a network match.
fn luaInputLeave(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.input.leave");
    const self = ScriptRuntime.fromState(lua);
    const player = std.math.cast(u8, lua.checkInteger(1)) orelse 0;
    lua.pushBoolean(if (self.controllers_hook) |hook| hook.leave(hook.ctx, player) else false);
    return 1;
}

// ─── zigame.save.* ──────────────────────────────────────────────────────────
// The saved game: the scene's variables and every entity marked `Persist`.
// Everything here answers rather than throws — a game must not die because a
// disk is full — and a runtime with no host (a scripting unit test) answers
// false and an empty list.

// ─── `zigame.ui.*` (docs/UI.md) ────────────────────────────────────────────
//
// Two verbs and two questions. A runtime with no host (a scripting unit test)
// answers false and an empty name, exactly like `zigame.save.*`.

fn luaUiShow(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.ui.show");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.screen_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(hook.show(hook.ctx, lua.checkString(1), false));
    return 1;
}

fn luaUiHide(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.ui.hide");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.screen_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    // `zigame.ui.hide()` with no name takes the front screen down.
    const name = if (lua.isNoneOrNil(1)) "" else lua.checkString(1);
    lua.pushBoolean(hook.hide(hook.ctx, name));
    return 1;
}

fn luaUiToggle(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.ui.toggle");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.screen_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(hook.show(hook.ctx, lua.checkString(1), true));
    return 1;
}

fn luaUiShown(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const hook = self.screen_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(hook.isShown(hook.ctx, lua.checkString(1)));
    return 1;
}

/// `zigame.ui.focus(screen)` — the name of the widget the focus is on, or nil.
fn luaUiFocus(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const hook = self.screen_hook orelse {
        lua.pushNil();
        return 1;
    };
    var buffer: [96]u8 = undefined;
    const name = hook.focus(hook.ctx, lua.checkString(1), &buffer);
    if (name.len == 0) {
        lua.pushNil();
        return 1;
    }
    _ = lua.pushString(name);
    return 1;
}

/// `zigame.ui.set_text([screen,] widget, text)` -> bool.
fn luaUiSetText(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.ui.set_text");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.screen_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const setter = hook.setText orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const has_screen = !lua.isNoneOrNil(3);
    const screen = if (has_screen) lua.checkString(1) else "";
    const widget = lua.checkString(if (has_screen) 2 else 1);
    const text = lua.checkString(if (has_screen) 3 else 2);
    lua.pushBoolean(setter(hook.ctx, screen, widget, text));
    return 1;
}

/// `zigame.ui.get_text([screen,] widget)` -> string or nil.
fn luaUiGetText(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const hook = self.screen_hook orelse {
        lua.pushNil();
        return 1;
    };
    const getter = hook.getText orelse {
        lua.pushNil();
        return 1;
    };
    const has_screen = !lua.isNoneOrNil(2);
    const screen = if (has_screen) lua.checkString(1) else "";
    const widget = lua.checkString(if (has_screen) 2 else 1);
    var buffer: [256]u8 = undefined;
    const text = getter(hook.ctx, screen, widget, &buffer) orelse {
        lua.pushNil();
        return 1;
    };
    _ = lua.pushString(text);
    return 1;
}

/// `zigame.ui.set_visible([screen,] widget, visible)` -> bool.
fn luaUiSetVisible(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.ui.set_visible");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.screen_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const setter = hook.setVisible orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const has_screen = !lua.isNoneOrNil(3);
    const screen = if (has_screen) lua.checkString(1) else "";
    const widget = lua.checkString(if (has_screen) 2 else 1);
    const visible = lua.toBoolean(if (has_screen) 3 else 2);
    lua.pushBoolean(setter(hook.ctx, screen, widget, visible));
    return 1;
}

/// `zigame.ui.set_image([screen,] widget, texture)` -> bool.
fn luaUiSetImage(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.ui.set_image");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.screen_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const setter = hook.setImage orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const has_screen = !lua.isNoneOrNil(3);
    const screen = if (has_screen) lua.checkString(1) else "";
    const widget = lua.checkString(if (has_screen) 2 else 1);
    const texture = lua.checkString(if (has_screen) 3 else 2);
    lua.pushBoolean(setter(hook.ctx, screen, widget, texture));
    return 1;
}

/// `zigame.ui.set_bar([screen,] widget, value [, max])` -> bool.
fn luaUiSetBar(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.ui.set_bar");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.screen_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const setter = hook.setBar orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const has_screen = lua.typeOf(2) == .string;
    const screen = if (has_screen) lua.checkString(1) else "";
    const widget = lua.checkString(if (has_screen) 2 else 1);
    const val_idx: i32 = if (has_screen) 3 else 2;
    const max_idx: i32 = val_idx + 1;
    const value: f32 = @floatCast(lua.checkNumber(val_idx));
    const max_val: ?f32 = if (lua.isNoneOrNil(max_idx)) null else @floatCast(lua.checkNumber(max_idx));
    lua.pushBoolean(setter(hook.ctx, screen, widget, value, max_val));
    return 1;
}

/// `zigame.ui.set_focus([screen,] widget)` -> bool.
fn luaUiSetFocus(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.ui.set_focus");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.screen_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const setter = hook.setFocus orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const has_screen = !lua.isNoneOrNil(2);
    const screen = if (has_screen) lua.checkString(1) else "";
    const widget = lua.checkString(if (has_screen) 2 else 1);
    lua.pushBoolean(setter(hook.ctx, screen, widget));
    return 1;
}

/// `zigame.ui.fade(alpha [, duration [, color]])` — fade the full-screen overlay curtain.
fn luaUiFade(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.ui.fade");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.screen_hook orelse return 0;
    const fader = hook.fade orelse return 0;
    const alpha: f32 = @floatCast(lua.checkNumber(1));
    const duration: f32 = if (lua.isNoneOrNil(2)) 0 else @floatCast(lua.checkNumber(2));
    var color: ?[4]f32 = null;
    if (!lua.isNoneOrNil(3) and lua.typeOf(3) == .table) {
        const abs = lua.absIndex(3);
        const r: f32 = @floatCast(tableNumber(lua, abs, "r") orelse tableNumber(lua, abs, "x") orelse blk: {
            _ = lua.getIndexRaw(abs, 1);
            defer lua.pop(1);
            break :blk lua.toNumber(-1) catch 0;
        });
        const g: f32 = @floatCast(tableNumber(lua, abs, "g") orelse tableNumber(lua, abs, "y") orelse blk: {
            _ = lua.getIndexRaw(abs, 2);
            defer lua.pop(1);
            break :blk lua.toNumber(-1) catch 0;
        });
        const b: f32 = @floatCast(tableNumber(lua, abs, "b") orelse tableNumber(lua, abs, "z") orelse blk: {
            _ = lua.getIndexRaw(abs, 3);
            defer lua.pop(1);
            break :blk lua.toNumber(-1) catch 0;
        });
        const a: f32 = @floatCast(tableNumber(lua, abs, "a") orelse tableNumber(lua, abs, "w") orelse blk: {
            _ = lua.getIndexRaw(abs, 4);
            defer lua.pop(1);
            break :blk lua.toNumber(-1) catch 1;
        });
        color = .{ r, g, b, a };
    }
    fader(hook.ctx, alpha, duration, color);
    return 0;
}

// ─── `zigame.scene.*` ───────────────────────────────────────────────
//
// Three calls. A load or an unload is a REQUEST performed after the frame (a
// world cannot change under the script walking it), answered true when it was
// queued; `loaded` is the list as it stands, the base first.

/// `zigame.scene.load(path [, mode])` — mode is "replace" (the default),
/// "additive" or "swap" (load it, and unload the scene this script's entity
/// is in: a door from one level to the next).
fn luaSceneLoad(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.scene.load");
    const self = ScriptRuntime.fromState(lua);
    const path = lua.checkString(1);
    const mode = if (lua.isNoneOrNil(2)) "replace" else lua.checkString(2);
    if (!std.mem.eql(u8, mode, "replace") and !std.mem.eql(u8, mode, "additive") and !std.mem.eql(u8, mode, "swap")) {
        raise(lua, "zigame.scene.load: mode \"{s}\" is not replace, additive or swap (unload is zigame.scene.unload)", .{mode});
    }
    const hook = self.scene_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const entity: ?Entity = if (self.current) |instance| instance.entity else null;
    lua.pushBoolean(hook.request(hook.ctx, path, mode, entity));
    return 1;
}

/// `zigame.scene.unload(path)` — take one loaded scene out after the frame.
fn luaSceneUnload(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.scene.unload");
    const self = ScriptRuntime.fromState(lua);
    const path = lua.checkString(1);
    const hook = self.scene_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(hook.request(hook.ctx, path, "unload", null));
    return 1;
}

/// `zigame.scene.loaded()` — `{ "scenes/game.json", "scenes/level1.json" }`.
fn luaSceneLoaded(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.newTable();
    const hook = self.scene_hook orelse return 1;
    var buffer: [160]u8 = undefined;
    for (0..hook.count(hook.ctx)) |index| {
        const path = hook.pathAt(hook.ctx, index, &buffer);
        _ = lua.pushString(path);
        lua.setIndexRaw(-2, @intCast(index + 1));
    }
    return 1;
}

/// `zigame.scene.set_persistent(entity, bool)` -> bool. Marks an entity (and its
/// subtree) to live in the persistent base scene across additive/swap unloads.
fn luaSceneSetPersistent(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.scene.set_persistent");
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const persistent = lua.toBoolean(2);
    const hook = self.scene_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const setter = hook.setPersistent orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(setter(hook.ctx, entity, persistent));
    return 1;
}

fn luaTimeElapsed(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.pushNumber(if (self.time_hook) |hook| hook.elapsed(hook.ctx) else 0);
    return 1;
}

fn luaTimeTick(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.pushInteger(@intCast(if (self.time_hook) |hook| hook.frame(hook.ctx) else 0));
    return 1;
}

fn luaTimeScale(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.pushNumber(if (self.time_hook) |hook| hook.scale(hook.ctx) else 1);
    return 1;
}

fn luaTimeSetScale(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.time.set_scale");
    const self = ScriptRuntime.fromState(lua);
    const scale: f32 = @floatCast(lua.checkNumber(1));
    if (self.time_hook) |hook| hook.setScale(hook.ctx, scale);
    return 0;
}

/// `zigame.time.paused()` — a screen froze the world on this frame
/// (docs/SCRIPTING.md -> "While the world is paused"): what a script that
/// `runs_while_paused` asks to tell the menu's frames from the game's.
fn luaTimePaused(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.pushBoolean(self.world_paused);
    return 1;
}

fn luaAppQuit(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.app.quit");
    const self = ScriptRuntime.fromState(lua);
    if (self.time_hook) |hook| hook.quit(hook.ctx);
    return 0;
}

// ─── `zigame.levels.*` ────────────────────────────────────────────────────
//
// Three requests performed after the frame, like a `start_level` row, and two
// questions. A runtime with no host answers false, nil and an empty list.

/// `zigame.levels.start([level])` — a level's name, its number from 1,
/// "next", "current", or nothing to continue (the first level not yet
/// completed). True when it was queued.
fn luaLevelsStart(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.levels.start");
    const self = ScriptRuntime.fromState(lua);
    var number_buffer: [24]u8 = undefined;
    const target: []const u8 = switch (lua.typeOf(1)) {
        .none, .nil => "",
        .number => blk: {
            const raw = lua.toInteger(1) catch raise(lua, "zigame.levels.start: a level number is a whole number from 1", .{});
            break :blk std.fmt.bufPrint(&number_buffer, "{d}", .{raw}) catch "";
        },
        else => lua.checkString(1),
    };
    const hook = self.level_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(hook.request(hook.ctx, .start, target));
    return 1;
}

/// `zigame.levels.complete()` — the level being played is won.
fn luaLevelsComplete(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.levels.complete");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.level_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(hook.request(hook.ctx, .complete, ""));
    return 1;
}

/// `zigame.levels.leave()` — back to the menu.
fn luaLevelsLeave(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.levels.leave");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.level_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(hook.request(hook.ctx, .leave, ""));
    return 1;
}

/// `zigame.levels.current()` — `{ number, name, scene, time }` of the level
/// being played, or nil.
fn luaLevelsCurrent(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const hook = self.level_hook orelse {
        lua.pushNil();
        return 1;
    };
    const index = hook.current(hook.ctx) orelse {
        lua.pushNil();
        return 1;
    };
    const info = hook.level(hook.ctx, index) orelse {
        lua.pushNil();
        return 1;
    };
    lua.createTable(0, 4);
    lua.pushInteger(@intCast(index + 1));
    lua.setField(-2, "number");
    _ = lua.pushString(info.name);
    lua.setField(-2, "name");
    _ = lua.pushString(info.scene);
    lua.setField(-2, "scene");
    lua.pushNumber(hook.time(hook.ctx));
    lua.setField(-2, "time");
    return 1;
}

/// `zigame.levels.list()` — every level in play order: `{ number, name,
/// scene, unlocked, completed, best_time, best_score }` (the bests nil until
/// there is one).
fn luaLevelsList(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.newTable();
    const hook = self.level_hook orelse return 1;
    for (0..hook.count(hook.ctx)) |index| {
        const info = hook.level(hook.ctx, index) orelse continue;
        lua.createTable(0, 7);
        lua.pushInteger(@intCast(index + 1));
        lua.setField(-2, "number");
        _ = lua.pushString(info.name);
        lua.setField(-2, "name");
        _ = lua.pushString(info.scene);
        lua.setField(-2, "scene");
        lua.pushBoolean(info.unlocked);
        lua.setField(-2, "unlocked");
        lua.pushBoolean(info.completed);
        lua.setField(-2, "completed");
        if (info.best_time) |seconds| lua.pushNumber(seconds) else lua.pushNil();
        lua.setField(-2, "best_time");
        if (info.best_score) |score| lua.pushNumber(score) else lua.pushNil();
        lua.setField(-2, "best_score");
        lua.setIndexRaw(-2, @intCast(index + 1));
    }
    return 1;
}

fn luaSaveWrite(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.save.write");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.save_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const slot = lua.checkString(1);
    // A state that holds itself, or one larger than a save may be, is
    // refused rather than written (`ScriptRuntime.exportPersistStatesJson`);
    // the script gets `false` and why, still without an error.
    self.state_refusal = .none;
    const landed = hook.write(hook.ctx, slot);
    lua.pushBoolean(landed);
    if (!landed) {
        if (self.state_refusal.describe()) |why| {
            _ = lua.pushString(why);
            return 2;
        }
    }
    return 1;
}

fn luaSaveRead(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.save.read");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.save_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(hook.read(hook.ctx, lua.checkString(1)));
    return 1;
}

fn luaSaveDelete(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.save.delete");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.save_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(hook.remove(hook.ctx, lua.checkString(1)));
    return 1;
}

/// `zigame.save.list()` — the slot names, oldest first, as a Lua array. What a
/// title screen's slot picker draws.
fn luaSaveList(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.newTable();
    const hook = self.save_hook orelse return 1;
    const total = hook.count(hook.ctx);
    var buffer: [96]u8 = undefined;
    var index: usize = 0;
    while (index < total) : (index += 1) {
        const name = hook.slotAt(hook.ctx, index, &buffer);
        if (name.len == 0) continue;
        _ = lua.pushString(name);
        lua.setIndexRaw(-2, @intCast(index + 1));
    }
    return 1;
}

/// `zigame.save.on_load(fn)`: `fn(saved)` whenever a saved game was loaded,
/// with what the save said (`save_loaded.zig`). Answers a handle whose
/// `cancel()` stops it, as `zigame.on` does.
fn luaSaveOnLoad(lua: *Lua) i32 {
    refuseReadOnly(lua, save_loaded.event);
    const self = ScriptRuntime.fromState(lua);
    const instance = currentInstance(self, lua);
    lua.checkType(1, .function);
    lua.pushValue(1);
    const fn_ref = takeRefOn(lua);
    const id = self.addListener(instance, save_loaded.event, fn_ref) catch {
        self.dropRef(fn_ref);
        raise(lua, "out of memory registering a listener", .{});
    };
    pushHandle(self, lua, id);
    return 1;
}

// ─── zigame.physics.* ───────────────────────────────────────────────────────
// What a platformer needs and nothing else: push a body, set or read its
// velocity, cast a ray, drive a `CharacterBody` (`move`/`jump`/`is_grounded`)
// and ask whether two things are touching. Everything else about a body is
// component data and already reachable through `self:get("RigidBody")`.

/// The simulation, or a Lua error naming why there is none. A script asking for
/// physics in a session that could not start it should say so loudly rather than
/// silently do nothing.
fn physicsWorld(self: *ScriptRuntime, lua: *Lua) *PhysicsWorld {
    return self.physics orelse
        raise(lua, "physics is not running in this session", .{});
}

/// A `{x, y, z}` or `{1, 2, 3}` table (or three numbers) at `index` as a vector.
pub fn vec3Arg(lua: *Lua, index: i32) core.math.Vec {
    const absolute = lua.absIndex(index);
    if (lua.typeOf(absolute) == .number) {
        // Three loose numbers: apply_impulse(e, 0, 5, 0).
        return core.math.vec3(
            @floatCast(lua.checkNumber(absolute)),
            @floatCast(lua.checkNumber(absolute + 1)),
            @floatCast(lua.checkNumber(absolute + 2)),
        );
    }
    if (lua.typeOf(absolute) != .table)
        raise(lua, "expected a vector table like {{x = 0, y = 5, z = 0}}", .{});
    var lanes: [3]f32 = @splat(0);
    for (0..3) |lane| {
        if (tableNumber(lua, absolute, axis_keys[lane])) |number| {
            lanes[lane] = @floatCast(number);
            continue;
        }
        if (tableIndexNumber(lua, absolute, @intCast(lane + 1))) |number| {
            lanes[lane] = @floatCast(number);
        }
    }
    return core.math.vec3(lanes[0], lanes[1], lanes[2]);
}

/// Push a plain `{x, y, z}` table that also answers to `[1]`, `[2]`, `[3]` —
/// the same shape a vector component field returns.
pub fn pushVec3(lua: *Lua, value: core.math.Vec) void {
    // A `math.Vec` is a `@Vector`, which only takes comptime indices, so the
    // lanes go through an array before the loop reads them.
    const lanes: [4]f32 = value;
    lua.createTable(3, 3);
    for (0..3) |lane| {
        lua.pushNumber(lanes[lane]);
        lua.setField(-2, axis_keys[lane]);
        lua.pushNumber(lanes[lane]);
        lua.setIndexRaw(-2, @intCast(lane + 1));
    }
}

/// `zigame.physics.apply_impulse(entity, {x, y, z})` — an instantaneous push in
/// newton-seconds. Returns true when it reached a dynamic body.
fn luaPhysicsApplyImpulse(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.physics.apply_impulse");
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    const entity = entityArg(lua, 1);
    lua.pushBoolean(world.applyImpulse(entity, vec3Arg(lua, 2)));
    return 1;
}

/// `zigame.physics.set_velocity(entity, {x, y, z})` — metres per second.
/// Returns true when it reached a dynamic body.
fn luaPhysicsSetVelocity(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.physics.set_velocity");
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    const entity = entityArg(lua, 1);
    lua.pushBoolean(world.setVelocity(entity, vec3Arg(lua, 2)));
    return 1;
}

/// `zigame.physics.get_velocity(entity)` → `{x, y, z}`, or nil when the entity
/// has no dynamic body.
fn luaPhysicsGetVelocity(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    const velocity = world.getVelocity(entityArg(lua, 1)) orelse {
        lua.pushNil();
        return 1;
    };
    pushVec3(lua, velocity);
    return 1;
}

/// Helper: parse an optional Lua filter table `{layer=, layers=, ignore=, include_triggers=, include_characters=}`.
fn parseQueryFilter(
    lua: *Lua,
    index: i32,
    matrix: physics_mod.LayerMatrix,
    ignore_buf: *[32]Entity,
) physics_mod.QueryFilter {
    var filter = physics_mod.QueryFilter{};
    if (lua.isNoneOrNil(index)) return filter;
    const abs = lua.absIndex(index);
    if (lua.typeOf(abs) != .table) raise(lua, "expected a physics query filter table", .{});

    // `include_triggers`
    _ = lua.getField(abs, "include_triggers");
    if (lua.typeOf(-1) == .boolean) filter.include_triggers = lua.toBoolean(-1);
    lua.pop(1);

    // `include_characters`
    _ = lua.getField(abs, "include_characters");
    if (lua.typeOf(-1) == .boolean) filter.include_characters = lua.toBoolean(-1);
    lua.pop(1);

    // `layer = "enemy"` or `layers = {"world", "enemy"}`
    _ = lua.getField(abs, "layer");
    if (lua.typeOf(-1) == .string) {
        const name = lua.toString(-1) catch "";
        if (matrix.indexOf(name)) |layer_idx| {
            filter.layer_mask = @as(u32, 1) << @intCast(layer_idx);
        } else {
            filter.layer_mask = 0;
        }
    }
    lua.pop(1);

    _ = lua.getField(abs, "layers");
    if (lua.typeOf(-1) == .table) {
        var mask: u32 = 0;
        const tbl = lua.absIndex(-1);
        var idx: i32 = 1;
        while (idx <= 32) : (idx += 1) {
            const elem_type = lua.getIndexRaw(tbl, idx);
            if (elem_type == .nil) {
                lua.pop(1);
                break;
            }
            if (elem_type == .string) {
                const name = lua.toString(-1) catch "";
                if (matrix.indexOf(name)) |layer_idx| {
                    mask |= @as(u32, 1) << @intCast(layer_idx);
                }
            }
            lua.pop(1);
        }
        filter.layer_mask = mask;
    }
    lua.pop(1);

    // `ignore = {entity1, entity2}` or single entity
    _ = lua.getField(abs, "ignore");
    const ignore_type = lua.typeOf(-1);
    if (ignore_type == .table) {
        const tbl = lua.absIndex(-1);
        var count: usize = 0;
        var idx: i32 = 1;
        while (count < ignore_buf.len) : (idx += 1) {
            const elem_type = lua.getIndexRaw(tbl, idx);
            if (elem_type == .nil) {
                lua.pop(1);
                break;
            }
            ignore_buf[count] = entityArg(lua, -1);
            count += 1;
            lua.pop(1);
        }
        filter.ignore = ignore_buf[0..count];
    } else if (ignore_type == .number or ignore_type == .userdata) {
        ignore_buf[0] = entityArg(lua, -1);
        filter.ignore = ignore_buf[0..1];
    }
    lua.pop(1);

    return filter;
}

/// A hit on a character that can fall also says where: `part` and `bone`, the
/// `region` of the body (`head`, `left arm`), and the `ragdoll` it belongs to.
fn pushRaycastHit(self: *ScriptRuntime, lua: *Lua, hit: physics_mod.RaycastHit) void {
    lua.createTable(0, 4);
    if (hit.part != physics_mod.types.no_part) if (self.animation_library) |library| {
        if (physics_mod.ragdoll_control.of(self.world, library, hit.owner)) |character| {
            lua.pushInteger(hit.part);
            lua.setField(-2, "part");
            _ = lua.pushString(character.boneOf(hit.part));
            lua.setField(-2, "bone");
            _ = lua.pushString(character.regionOf(hit.part));
            lua.setField(-2, "region");
            pushEntityHandle(self, lua, hit.owner);
            lua.setField(-2, "ragdoll");
        }
    };
    pushEntityHandle(self, lua, hit.entity);
    lua.setField(-2, "entity");
    pushVec3(lua, hit.point);
    lua.setField(-2, "point");
    pushVec3(lua, hit.normal);
    lua.setField(-2, "normal");
    lua.pushNumber(hit.distance);
    lua.setField(-2, "distance");
}

// ─── Lag compensation: `as_seen_by` (docs/NETWORKING.md → "Lag compensation") ──

const lag_comp = core.net.state_sync.lag_comp;
const past_figures = core.net.state_sync.past_figures;
const Judge = @import("../net/judge.zig").Judge;

/// `as_seen_by = slot` in the query's filter table at `index`, or null.
fn seenBy(lua: *Lua, index: i32) ?u8 {
    if (lua.isNoneOrNil(index) or lua.typeOf(index) != .table) return null;
    _ = lua.getField(lua.absIndex(index), "as_seen_by");
    defer lua.pop(1);
    if (lua.typeOf(-1) != .number) return null;
    const slot = lua.toNumber(-1) catch return null;
    if (!(slot >= 1 and slot <= 255)) return null;
    return @intFromFloat(slot);
}

/// Which past player poses an `as_seen_by` query may meet: the filter's
/// rules, never the attacker's own (it is where it is now).
const SeenFilter = struct {
    world: *const core.ecs.World,
    filter: physics_mod.QueryFilter,
    matrix: physics_mod.LayerMatrix,
    attacker: u8,
    /// The characters met bone by bone and not by their capsule: those of then,
    /// or those the simulation has now.
    then: []const past_figures.Figure = &.{},
    now: ?*const PhysicsWorld = null,

    pub fn take(self: SeenFilter, pose: lag_comp.Pose) bool {
        if (past_figures.under(self.then, pose.entity).len > 0) return false;
        if (self.now) |simulation| if (simulation.meetsParts(pose.entity)) return false;
        return self.allows(pose, "");
    }

    /// Whether the parts of `figure` count.
    fn takeParts(self: SeenFilter, figure: *const past_figures.Figure) bool {
        const ragdoll = self.world.getComponent(figure.entity, core.components.Ragdoll) orelse return false;
        for (self.filter.ignore) |ignored| if (ignored == figure.entity) return false;
        return self.allows(.{
            .entity = figure.carrier,
            .slot = figure.slot,
            .centre = @splat(0),
            .rotation = .{ 0, 0, 0, 1 },
            .shape = .none,
            .trigger = false,
            // One that lies is bodies like any other, as it is in the present.
            .character = !figure.lies,
        }, ragdoll.getLayer());
    }

    /// `layer` is the one it is on, when it is not that of its body.
    fn allows(self: SeenFilter, pose: lag_comp.Pose, layer_name: []const u8) bool {
        if (pose.slot == self.attacker) return false;
        for (self.filter.ignore) |ignored| {
            if (ignored == pose.entity) return false;
        }
        if (pose.trigger and !self.filter.include_triggers) return false;
        if (pose.character and !self.filter.include_characters) return false;
        if (self.filter.layer_mask != ~@as(u32, 0)) {
            const name: []const u8 = if (layer_name.len > 0)
                layer_name
            else if (self.world.getComponent(pose.entity, core.components.Collider)) |collider|
                collider.layer[0..collider.layer_len]
            else if (self.world.getComponent(pose.entity, core.components.CharacterBody)) |character|
                character.layer[0..character.layer_len]
            else
                "";
            const layer = self.matrix.indexOf(name) orelse 0;
            if (self.filter.layer_mask & (@as(u32, 1) << @intCast(@min(layer, 31))) == 0) return false;
        }
        return true;
    }
};

/// The judge of a query as seen by `seen`, in a project with fair hits
/// (docs/NETWORKING.md → "Fair hits"); null: nothing to look back to, or a
/// project without them, where only the players are asked of the past.
fn judgeOf(self: *ScriptRuntime, lua: *Lua, world: *PhysicsWorld, seen: ?u8) ?Judge {
    const slot = seen orelse return null;
    return Judge.open(self.lag_comp, self.world, world, slot) catch raise(lua, "out of memory", .{});
}

/// A client never decides a hit as seen by anyone: the host does. Without fair
/// hits three of the queries do not know `as_seen_by` (`only_fair`).
fn hostDecides(self: *const ScriptRuntime, seen: ?u8, only_fair: bool) bool {
    if (seen == null) return false;
    const history = self.lag_comp orelse return false;
    return history.view_only and (!only_fair or history.fair != null);
}

/// Whether a physics hit is on a player other than the attacker (those are
/// asked of the past instead).
fn otherPlayer(world: *const core.ecs.World, entity: Entity, attacker: u8) bool {
    const owner = lag_comp.slotOf(world, entity);
    return owner != 0 and owner != attacker;
}

/// A sphere, asked whether it touches somebody as they were.
const SphereAsked = struct {
    centre: [3]f32,
    radius: f32,

    pub fn touches(self: SphereAsked, pose: lag_comp.Pose) bool {
        return lag_comp.sphereOverlaps(pose, self.centre, self.radius);
    }
};

fn toArray(vector: core.math.Vec) [3]f32 {
    return .{ vector[0], vector[1], vector[2] };
}

/// **A ray as `slot`'s person saw it**: the world in the present, the other
/// players where that client drew them (the host's pose history, rewound by
/// the frame's view lag), a character with a `Ragdoll` bone by bone; the
/// nearest wins.
fn seenRaycast(self: *ScriptRuntime, world: *PhysicsWorld, slot: u8, origin: core.math.Vec, direction: core.math.Vec, max_distance: f32, filter: physics_mod.QueryFilter) error{OutOfMemory}!?physics_mod.RaycastHit {
    var hits: [64]physics_mod.RaycastHit = undefined;
    const count = world.raycastAll(origin, direction, max_distance, filter, &hits);
    var best: ?physics_mod.RaycastHit = null;
    const then = if (self.lag_comp) |history| history.figuresOf(slot) else null;
    for (hits[0..count]) |hit| {
        // With nothing to go back to, their bones are where they are.
        const is_now = then == null and hit.part != physics_mod.types.no_part;
        if (!is_now and otherPlayer(self.world, hit.entity, slot)) continue;
        best = hit;
        break;
    }
    var poses: std.ArrayList(lag_comp.Pose) = .empty;
    defer poses.deinit(self.allocator);
    _ = try lag_comp.viewOf(self.allocator, self.lag_comp, self.world, slot, &poses);
    const accept = SeenFilter{
        .world = self.world,
        .filter = filter,
        .matrix = world.layerMatrix(),
        .attacker = slot,
        .then = if (then) |view| view.older else &.{},
        .now = if (then == null) world else null,
    };
    if (lag_comp.raycast(poses.items, toArray(origin), toArray(direction), max_distance, accept)) |past| {
        if (best == null or past.distance < best.?.distance) best = .{
            .entity = past.entity,
            .point = .{ past.point[0], past.point[1], past.point[2], 0 },
            .normal = .{ past.normal[0], past.normal[1], past.normal[2], 0 },
            .distance = past.distance,
        };
    }
    const view = then orelse return best;
    const library = self.animation_library orelse return best;
    for (view.older) |*figure| {
        if (!accept.takeParts(figure)) continue;
        const met = past_figures.meet(library.frameAllocator(), self.world, world, library, &view, figure, origin, direction, max_distance, 0) orelse continue;
        if (best == null or met.distance < best.?.distance) best = met;
    }
    return best;
}

/// `entities[0..found]`, the players among them, as `slot`'s person saw it:
/// the other players where that client drew them, the rest now. How many stay.
fn seenOverlap(self: *ScriptRuntime, world: *PhysicsWorld, slot: u8, center: core.math.Vec, radius: f32, filter: physics_mod.QueryFilter, entities: []Entity, found: usize) error{OutOfMemory}!usize {
    var poses: std.ArrayList(lag_comp.Pose) = .empty;
    defer poses.deinit(self.allocator);
    const looks_back = try lag_comp.viewOf(self.allocator, self.lag_comp, self.world, slot, &poses);
    var count: usize = 0;
    for (entities[0..found]) |entity| {
        // Now, one that lies is where its parts are and not its capsule.
        if (otherPlayer(self.world, entity, slot) and (looks_back or !core.components.ragdoll_mod.lies(self.world, entity))) continue;
        entities[count] = entity;
        count += 1;
    }
    const accept = SeenFilter{ .world = self.world, .filter = filter, .matrix = world.layerMatrix(), .attacker = slot };
    const view = if (self.lag_comp) |history| history.figuresOf(slot) else null;
    const asked = SphereAsked{ .centre = toArray(center), .radius = radius };
    for (poses.items) |pose| {
        if (count >= entities.len) break;
        if (!looks_back and core.components.ragdoll_mod.lies(self.world, pose.entity)) continue;
        if (pose.bones == .all) {
            if (!touchesLying(self, accept, &(view orelse continue), pose.entity, asked)) continue;
        } else if (!accept.take(pose) or !asked.touches(pose)) continue;
        if (std.mem.indexOfScalar(Entity, entities[0..count], pose.entity) != null) continue;
        entities[count] = pose.entity;
        count += 1;
    }
    return count;
}

/// Whether a sphere meets whoever `carrier` carried and that lay at the moment
/// `view` is of.
fn touchesLying(self: *ScriptRuntime, accept: SeenFilter, view: *const past_figures.View, carrier: Entity, asked: SphereAsked) bool {
    const library = self.animation_library orelse return false;
    for (past_figures.under(view.older, carrier)) |*figure| {
        if (figure.lies and accept.takeParts(figure)) return past_figures.touches(library.frameAllocator(), self.world, library, view, carrier, asked);
    }
    return false;
}

fn luaPhysicsApplyForce(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.physics.apply_force");
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    lua.pushBoolean(world.applyForce(entityArg(lua, 1), vec3Arg(lua, 2)));
    return 1;
}

fn luaPhysicsApplyForceAtPoint(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.physics.apply_force_at_point");
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    lua.pushBoolean(world.applyForceAtPoint(entityArg(lua, 1), vec3Arg(lua, 2), vec3Arg(lua, 3)));
    return 1;
}

fn luaPhysicsApplyImpulseAtPoint(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.physics.apply_impulse_at_point");
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    lua.pushBoolean(world.applyImpulseAtPoint(entityArg(lua, 1), vec3Arg(lua, 2), vec3Arg(lua, 3)));
    return 1;
}

fn luaPhysicsApplyTorque(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.physics.apply_torque");
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    lua.pushBoolean(world.applyTorque(entityArg(lua, 1), vec3Arg(lua, 2)));
    return 1;
}

fn luaPhysicsApplyAngularImpulse(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.physics.apply_angular_impulse");
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    lua.pushBoolean(world.applyAngularImpulse(entityArg(lua, 1), vec3Arg(lua, 2)));
    return 1;
}

fn luaPhysicsSetAngularVelocity(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.physics.set_angular_velocity");
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    lua.pushBoolean(world.setAngularVelocity(entityArg(lua, 1), vec3Arg(lua, 2)));
    return 1;
}

fn luaPhysicsGetAngularVelocity(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    const velocity = world.getAngularVelocity(entityArg(lua, 1)) orelse {
        lua.pushNil();
        return 1;
    };
    pushVec3(lua, velocity);
    return 1;
}

fn luaPhysicsGetGravity(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    pushVec3(lua, world.getGravity());
    return 1;
}

fn luaPhysicsSetGravity(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.physics.set_gravity");
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    world.setGravity(vec3Arg(lua, 1));
    return 0;
}

fn luaPhysicsTeleport(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.physics.teleport");
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    const entity = entityArg(lua, 1);
    const position = vec3Arg(lua, 2);
    var rotation: ?core.math.Quat = null;
    if (!lua.isNoneOrNil(3)) {
        const abs = lua.absIndex(3);
        if (lua.typeOf(abs) != .table) raise(lua, "zigame.physics.teleport: expected rotation quaternion {{x, y, z, w}}", .{});
        const rx: f32 = @floatCast(tableNumber(lua, abs, "x") orelse 0);
        const ry: f32 = @floatCast(tableNumber(lua, abs, "y") orelse 0);
        const rz: f32 = @floatCast(tableNumber(lua, abs, "z") orelse 0);
        const rw: f32 = @floatCast(tableNumber(lua, abs, "w") orelse 1);
        rotation = .{ rx, ry, rz, rw };
    }
    const ok = world.teleport(entity, position, rotation);
    if (ok) {
        if (self.world.getComponentMut(entity, core.Transform)) |transform| {
            transform.position = position;
            // The rotation the engine took: the door's normalized copy, so
            // the drawn mesh and the collider agree (docs/PHYSICS.md).
            if (rotation) |quat| transform.rotation = physics_mod.world.door.rotation(quat) orelse quat;
        }
    }
    lua.pushBoolean(ok);
    return 1;
}

/// `zigame.physics.raycast(origin, direction [, max_distance [, filter]])` →
/// `{entity, point, normal, distance}` or nil.
fn luaPhysicsRaycast(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    const origin = vec3Arg(lua, 1);
    const direction = vec3Arg(lua, 2);
    const max_distance: f32 = if (lua.isNoneOrNil(3))
        1000.0
    else
        @floatCast(lua.checkNumber(3));
    var ignore_buf: [32]Entity = undefined;
    const filter = parseQueryFilter(lua, 4, world.layerMatrix(), &ignore_buf);
    const seen = seenBy(lua, 4);
    if (hostDecides(self, seen, false)) {
        lua.pushNil();
        return 1;
    }
    var judge = judgeOf(self, lua, world, seen);
    const found = if (judge) |*fair|
        fair.cast(origin, direction, max_distance, 0, filter)
    else if (seen) |slot|
        seenRaycast(self, world, slot, origin, direction, max_distance, filter) catch raise(lua, "out of memory", .{})
    else
        world.raycastFiltered(origin, direction, max_distance, filter);
    const hit = found orelse {
        lua.pushNil();
        return 1;
    };
    pushRaycastHit(self, lua, hit);
    return 1;
}

/// `zigame.physics.raycast_all(origin, direction [, max_distance [, filter]])` →
/// array of `{entity, point, normal, distance}` sorted closest first.
fn luaPhysicsRaycastAll(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    const origin = vec3Arg(lua, 1);
    const direction = vec3Arg(lua, 2);
    const max_distance: f32 = if (lua.isNoneOrNil(3))
        1000.0
    else
        @floatCast(lua.checkNumber(3));
    var ignore_buf: [32]Entity = undefined;
    const filter = parseQueryFilter(lua, 4, world.layerMatrix(), &ignore_buf);
    var hits: [64]physics_mod.RaycastHit = undefined;
    const seen = seenBy(lua, 4);
    if (hostDecides(self, seen, true)) {
        lua.createTable(0, 0);
        return 1;
    }
    var judge = judgeOf(self, lua, world, seen);
    const count = if (judge) |*fair|
        fair.castAll(origin, direction, max_distance, filter, &hits)
    else
        world.raycastAll(origin, direction, max_distance, filter, &hits);
    lua.createTable(@intCast(count), 0);
    for (hits[0..count], 1..) |hit, index| {
        pushRaycastHit(self, lua, hit);
        lua.setIndexRaw(-2, @intCast(index));
    }
    return 1;
}

/// `zigame.physics.sphere_cast(origin, radius, direction [, max_distance [, filter]])` →
/// `{entity, point, normal, distance}` or nil.
fn luaPhysicsSphereCast(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    const origin = vec3Arg(lua, 1);
    const radius: f32 = @floatCast(lua.checkNumber(2));
    const direction = vec3Arg(lua, 3);
    const max_distance: f32 = if (lua.isNoneOrNil(4))
        1000.0
    else
        @floatCast(lua.checkNumber(4));
    var ignore_buf: [32]Entity = undefined;
    const filter = parseQueryFilter(lua, 5, world.layerMatrix(), &ignore_buf);
    const seen = seenBy(lua, 5);
    if (hostDecides(self, seen, true)) {
        lua.pushNil();
        return 1;
    }
    var judge = judgeOf(self, lua, world, seen);
    const found = if (judge) |*fair|
        fair.cast(origin, direction, max_distance, radius, filter)
    else
        world.sphereCast(origin, radius, direction, max_distance, filter);
    const hit = found orelse {
        lua.pushNil();
        return 1;
    };
    pushRaycastHit(self, lua, hit);
    return 1;
}

/// `zigame.physics.overlap_sphere(center, radius [, filter])` → array of entity handles.
fn luaPhysicsOverlapSphere(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    const center = vec3Arg(lua, 1);
    const radius: f32 = @floatCast(lua.checkNumber(2));
    var ignore_buf: [32]Entity = undefined;
    var filter = parseQueryFilter(lua, 3, world.layerMatrix(), &ignore_buf);
    filter.finds_all = self.world.overlaps_find_all;
    var entities: [128]Entity = undefined;
    const seen = seenBy(lua, 3);
    if (hostDecides(self, seen, false)) {
        lua.createTable(0, 0);
        return 1;
    }
    var judge = judgeOf(self, lua, world, seen);
    var count = if (judge) |*fair| fair.sphere(center, radius, filter, &entities) else world.overlapSphere(center, radius, filter, &entities);
    if (seen != null and judge == null) {
        count = seenOverlap(self, world, seen.?, center, radius, filter, &entities, count) catch raise(lua, "out of memory", .{});
    }
    lua.createTable(@intCast(count), 0);
    for (entities[0..count], 1..) |entity, index| {
        pushEntityHandle(self, lua, entity);
        lua.setIndexRaw(-2, @intCast(index));
    }
    return 1;
}

/// `zigame.physics.overlap_box(center, half_extents [, filter_or_rotation [, filter]])` → array of entity handles.
fn luaPhysicsOverlapBox(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    const center = vec3Arg(lua, 1);
    const half_extents = vec3Arg(lua, 2);
    var rotation: core.math.Quat = core.math.qidentity;
    var filter_arg: i32 = 3;
    if (!lua.isNoneOrNil(3) and lua.typeOf(3) == .table) {
        const abs = lua.absIndex(3);
        if (tableNumber(lua, abs, "w") != null) {
            rotation = .{
                @floatCast(tableNumber(lua, abs, "x") orelse 0),
                @floatCast(tableNumber(lua, abs, "y") orelse 0),
                @floatCast(tableNumber(lua, abs, "z") orelse 0),
                @floatCast(tableNumber(lua, abs, "w") orelse 1),
            };
            filter_arg = 4;
        }
    }
    var ignore_buf: [32]Entity = undefined;
    var filter = parseQueryFilter(lua, filter_arg, world.layerMatrix(), &ignore_buf);
    filter.finds_all = self.world.overlaps_find_all;
    var entities: [128]Entity = undefined;
    const seen = seenBy(lua, filter_arg);
    if (hostDecides(self, seen, true)) {
        lua.createTable(0, 0);
        return 1;
    }
    var judge = judgeOf(self, lua, world, seen);
    const count = if (judge) |*fair|
        fair.box(center, half_extents, rotation, filter, &entities)
    else
        world.overlapBox(center, half_extents, rotation, filter, &entities);
    lua.createTable(@intCast(count), 0);
    for (entities[0..count], 1..) |entity, index| {
        pushEntityHandle(self, lua, entity);
        lua.setIndexRaw(-2, @intCast(index));
    }
    return 1;
}

/// `zigame.physics.break_now(entity)` — shatter a `Breakable` immediately, returning piece count or nil.
fn luaPhysicsBreakNow(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.physics.break_now");
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const hook = self.break_now_hook orelse {
        lua.pushNil();
        return 1;
    };
    const pieces = hook.call(hook.ctx, entity) orelse {
        lua.pushNil();
        return 1;
    };
    lua.pushInteger(@intCast(pieces));
    return 1;
}

// ─── zigame.planet.* (docs/PROCGEN.md -> "From a script") ──────────────────

/// `zigame.planet.dig(x, y, z, r)` or `dig({x=, y=, z=}, r)` — make a sphere
/// of `r` metres (1 by default) air, in whichever Planet or TerrainVolume
/// holds the point. Answers how many of the finest chunks it reaches, the same
/// wherever a camera is: 0 when no world is there. Live only: the running
/// game's edit, never a file.
fn luaPlanetDig(lua: *Lua) i32 {
    return planetEdit(lua, .dig, "zigame.planet.dig");
}

/// `zigame.planet.fill(x, y, z, r)` — the same sphere made rock.
fn luaPlanetFill(lua: *Lua) i32 {
    return planetEdit(lua, .fill, "zigame.planet.fill");
}

/// `zigame.planet.smooth(x, y, z, r)` — the same sphere smoothed.
fn luaPlanetSmooth(lua: *Lua) i32 {
    return planetEdit(lua, .smooth, "zigame.planet.smooth");
}

/// `zigame.planet.dig_box(center, half_extents)` or `dig_box(cx, cy, cz, hx, hy, hz)` — carve an axis-aligned box.
fn luaPlanetDigBox(lua: *Lua) i32 {
    return planetEditBox(lua, .dig, "zigame.planet.dig_box");
}

/// `zigame.planet.fill_box(center, half_extents)` or `fill_box(cx, cy, cz, hx, hy, hz)` — fill an axis-aligned box.
fn luaPlanetFillBox(lua: *Lua) i32 {
    return planetEditBox(lua, .fill, "zigame.planet.fill_box");
}

fn planetEditBox(lua: *Lua, op: procgen_edits.Op, comptime what: []const u8) i32 {
    refuseReadOnly(lua, what);
    const self = ScriptRuntime.fromState(lua);
    const centre = vec3Arg(lua, 1);
    const half_index: i32 = if (lua.typeOf(1) == .number) 4 else 2;
    const half = vec3Arg(lua, half_index);
    inline for (0..3) |lane| {
        if (!(half[lane] > 0) or half[lane] > procgen_edits.max_extent) {
            raise(lua, what ++ ": half_extents are metres, above 0 and at most {d}", .{procgen_edits.max_extent});
        }
    }
    const hook = self.planet_hook orelse {
        lua.pushInteger(0);
        return 1;
    };
    const edit_box = hook.editBox orelse {
        lua.pushInteger(0);
        return 1;
    };
    const chunks = edit_box(hook.ctx, op, .{ centre[0], centre[1], centre[2] }, .{ half[0], half[1], half[2] }) orelse 0;
    lua.pushInteger(chunks);
    return 1;
}

/// `zigame.planet.biome(x, y, z)` — biome index (`0..7`) at a world point, or nil.
fn luaPlanetBiome(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const point = vec3Arg(lua, 1);
    const hook = self.planet_hook orelse {
        lua.pushNil();
        return 1;
    };
    const biome_fn = hook.biome orelse {
        lua.pushNil();
        return 1;
    };
    const index = biome_fn(hook.ctx, .{ point[0], point[1], point[2] }) orelse {
        lua.pushNil();
        return 1;
    };
    lua.pushInteger(index);
    return 1;
}

/// `zigame.planet.normal(x, y, z)` — surface normal from the density gradient at a world point, or nil.
fn luaPlanetNormal(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const point = vec3Arg(lua, 1);
    const hook = self.planet_hook orelse {
        lua.pushNil();
        return 1;
    };
    const normal_fn = hook.normal orelse {
        lua.pushNil();
        return 1;
    };
    const norm = normal_fn(hook.ctx, .{ point[0], point[1], point[2] }) orelse {
        lua.pushNil();
        return 1;
    };
    pushVec3(lua, core.math.vec3(norm[0], norm[1], norm[2]));
    return 1;
}

fn terrainXzAndEntity(lua: *Lua) struct { x: f32, z: f32, entity: ?Entity } {
    if (lua.typeOf(1) == .table) {
        const pt = crowdXzArg(lua, 1);
        const entity: ?Entity = if (lua.isNoneOrNil(2)) null else entityArg(lua, 2);
        return .{ .x = pt[0], .z = pt[1], .entity = entity };
    }
    const px: f32 = @floatCast(lua.checkNumber(1));
    const pz: f32 = @floatCast(lua.checkNumber(2));
    const entity: ?Entity = if (lua.isNoneOrNil(3)) null else entityArg(lua, 3);
    return .{ .x = px, .z = pz, .entity = entity };
}

fn sampleTerrainWorld(self: *ScriptRuntime, entity: Entity, world_x: f32, world_z: f32) ?struct { height: f32, normal: [3]f32 } {
    const terrain = self.world.getComponent(entity, core.components.Terrain) orelse return null;
    const transform = core.world_matrices.transformOf(self.world, entity);
    const scale_x = if (@abs(transform.scale[0]) > 1e-6) transform.scale[0] else 1;
    const scale_y = if (@abs(transform.scale[1]) > 1e-6) transform.scale[1] else 1;
    const scale_z = if (@abs(transform.scale[2]) > 1e-6) transform.scale[2] else 1;
    const rel = zm.f32x4(world_x - transform.position[0], 0, world_z - transform.position[2], 0);
    const inv_rot = zm.f32x4(-transform.rotation[0], -transform.rotation[1], -transform.rotation[2], transform.rotation[3]);
    const local_rot = zm.rotate(inv_rot, rel);
    const local_x = local_rot[0] / scale_x;
    const local_z = local_rot[2] / scale_z;
    const local_h, const local_n = if (terrain.getHeightmap().len > 0) mapped: {
        const hook = self.height_map_hook orelse return null;
        const map = hook.map(hook.ctx, entity) orelse return null;
        if (hook.ground) |ask| if (ask(hook.ctx, entity, local_x, local_z)) |ground| return .{ .height = ground.height, .normal = ground.normal };
        const scale = height_map.Scale.of(terrain.size, terrain.height);
        break :mapped .{ map.heightAt(scale, local_x, local_z) orelse return null, map.normalAt(scale, local_x, local_z) orelse return null };
    } else noise: {
        const size = @max(terrain.size, 0.1);
        const freq = @max(terrain.frequency, 0.0001);
        const octaves = std.math.clamp(terrain.octaves, 1, 12);
        const res = std.math.clamp(terrain.resolution, 2, 256);
        break :noise .{
            terrain_gen.sampleLocalHeight(size, terrain.height, freq, octaves, terrain.seed, local_x, local_z) orelse return null,
            terrain_gen.sampleLocalNormal(size, res, terrain.height, freq, octaves, terrain.seed, local_x, local_z) orelse return null,
        };
    };
    const scaled_pos = zm.f32x4(local_x * scale_x, local_h * scale_y, local_z * scale_z, 0);
    const world_pos = transform.position + zm.rotate(transform.rotation, scaled_pos);
    const scaled_n = zm.f32x4(local_n[0] / scale_x, local_n[1] / scale_y, local_n[2] / scale_z, 0);
    const rot_n = zm.rotate(transform.rotation, scaled_n);
    const norm_len = @sqrt(rot_n[0] * rot_n[0] + rot_n[1] * rot_n[1] + rot_n[2] * rot_n[2]);
    const world_n: [3]f32 = if (norm_len > 1e-6)
        .{ rot_n[0] / norm_len, rot_n[1] / norm_len, rot_n[2] / norm_len }
    else
        .{ 0, 1, 0 };
    return .{ .height = world_pos[1], .normal = world_n };
}

/// `zigame.terrain.height(x, z [, entity])` — world Y height of a `Terrain` heightfield, or nil.
fn luaTerrainHeight(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const args = terrainXzAndEntity(lua);
    if (args.entity) |entity| {
        const sample = sampleTerrainWorld(self, entity, args.x, args.z) orelse {
            lua.pushNil();
            return 1;
        };
        lua.pushNumber(sample.height);
        return 1;
    }
    for (self.world.entitiesWith(core.components.Terrain)) |entity| {
        if (sampleTerrainWorld(self, entity, args.x, args.z)) |sample| {
            lua.pushNumber(sample.height);
            return 1;
        }
    }
    lua.pushNil();
    return 1;
}

/// `zigame.terrain.normal(x, z [, entity])` — world-space unit surface normal of a `Terrain` heightfield, or nil.
fn luaTerrainNormal(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const args = terrainXzAndEntity(lua);
    if (args.entity) |entity| {
        const sample = sampleTerrainWorld(self, entity, args.x, args.z) orelse {
            lua.pushNil();
            return 1;
        };
        pushVec3(lua, core.math.vec3(sample.normal[0], sample.normal[1], sample.normal[2]));
        return 1;
    }
    for (self.world.entitiesWith(core.components.Terrain)) |entity| {
        if (sampleTerrainWorld(self, entity, args.x, args.z)) |sample| {
            pushVec3(lua, core.math.vec3(sample.normal[0], sample.normal[1], sample.normal[2]));
            return 1;
        }
    }
    lua.pushNil();
    return 1;
}

fn planetEdit(lua: *Lua, op: procgen_edits.Op, comptime what: []const u8) i32 {
    refuseReadOnly(lua, what);
    const self = ScriptRuntime.fromState(lua);
    const centre = vec3Arg(lua, 1);
    // Three loose numbers put the radius fourth; a table puts it second.
    const radius_index: i32 = if (lua.typeOf(1) == .number) 4 else 2;
    const radius: f32 = if (lua.isNoneOrNil(radius_index)) 1 else @floatCast(lua.checkNumber(radius_index));
    if (!(radius > 0) or radius > procgen_edits.max_extent) raise(lua, what ++ ": the radius is metres, above 0 and at most {d}", .{procgen_edits.max_extent});
    const hook = self.planet_hook orelse {
        lua.pushInteger(0);
        return 1;
    };
    const chunks = hook.edit(hook.ctx, op, .{ centre[0], centre[1], centre[2] }, radius) orelse 0;
    lua.pushInteger(chunks);
    return 1;
}

/// `zigame.planet.density(x, y, z)` — the density at a world point: negative
/// inside rock, positive in air, about 0 on the surface; nil where no
/// Planet or TerrainVolume is.
fn luaPlanetDensity(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const point = vec3Arg(lua, 1);
    const hook = self.planet_hook orelse {
        lua.pushNil();
        return 1;
    };
    const density = hook.density(hook.ctx, .{ point[0], point[1], point[2] }) orelse {
        lua.pushNil();
        return 1;
    };
    lua.pushNumber(density);
    return 1;
}

/// `zigame.planet.ground(x, y, z)` — the ground under a world point (or over
/// it, when the point is inside rock): the surface along the world's up
/// there, edits included, as `{x, y, z}`; nil where no world is. What a
/// walker stands on and what a dig aims at.
fn luaPlanetGround(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const point = vec3Arg(lua, 1);
    const hook = self.planet_hook orelse {
        lua.pushNil();
        return 1;
    };
    const ground_fn = hook.ground orelse {
        lua.pushNil();
        return 1;
    };
    const found = ground_fn(hook.ctx, .{ point[0], point[1], point[2] }) orelse {
        lua.pushNil();
        return 1;
    };
    pushVec3(lua, core.math.vec3(found[0], found[1], found[2]));
    return 1;
}

/// `zigame.planet.up(x, y, z)` — the world's up at a world point: away from a
/// planet's centre, a volume's +Y; nil where no world is.
fn luaPlanetUp(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const point = vec3Arg(lua, 1);
    const hook = self.planet_hook orelse {
        lua.pushNil();
        return 1;
    };
    const up_fn = hook.up orelse {
        lua.pushNil();
        return 1;
    };
    const up = up_fn(hook.ctx, .{ point[0], point[1], point[2] }) orelse {
        lua.pushNil();
        return 1;
    };
    pushVec3(lua, core.math.vec3(up[0], up[1], up[2]));
    return 1;
}

/// The most structures one call answers.
const max_script_structures: usize = 64;

/// `zigame.planet.structures()` — every structure the worlds placed by rule,
/// in the order they were placed: `{x, y, z, pieces}` each (world space).
fn luaPlanetStructures(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    var sites: [max_script_structures]ScriptRuntime.StructureSite = undefined;
    const count = structuresOf(self, &sites);
    lua.createTable(@intCast(count), 0);
    for (sites[0..count], 1..) |site, index| {
        pushSite(lua, site);
        lua.setIndexRaw(-2, @intCast(index));
    }
    return 1;
}

/// `zigame.planet.nearest_structure(x, y, z)` — the structure nearest a world
/// point: `{x, y, z, pieces, index, distance}` (index counted from 1), or nil
/// when there is none.
fn luaPlanetNearestStructure(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const point = vec3Arg(lua, 1);
    var sites: [max_script_structures]ScriptRuntime.StructureSite = undefined;
    const count = structuresOf(self, &sites);
    var best: ?usize = null;
    var best_distance: f32 = std.math.inf(f32);
    for (sites[0..count], 0..) |site, index| {
        const dx = site.position[0] - point[0];
        const dy = site.position[1] - point[1];
        const dz = site.position[2] - point[2];
        const distance = @sqrt(dx * dx + dy * dy + dz * dz);
        if (distance < best_distance) {
            best_distance = distance;
            best = index;
        }
    }
    const found = best orelse {
        lua.pushNil();
        return 1;
    };
    pushSite(lua, sites[found]);
    lua.pushInteger(@intCast(found + 1));
    lua.setField(-2, "index");
    lua.pushNumber(best_distance);
    lua.setField(-2, "distance");
    return 1;
}

fn structuresOf(self: *ScriptRuntime, out: []ScriptRuntime.StructureSite) usize {
    const hook = self.planet_hook orelse return 0;
    const structures_fn = hook.structures orelse return 0;
    return @min(structures_fn(hook.ctx, out), out.len);
}

fn pushSite(lua: *Lua, site: ScriptRuntime.StructureSite) void {
    pushVec3(lua, core.math.vec3(site.position[0], site.position[1], site.position[2]));
    lua.pushInteger(@intCast(site.pieces));
    lua.setField(-2, "pieces");
}

/// `zigame.physics.move(entity, {x, y, z})` — the horizontal speed in m/s a
/// `CharacterBody` should walk at from the next step on. y is ignored: vertical
/// motion is gravity and `jump`. The value is sticky, so a script sets it from
/// input every frame and a zero stops the character. Returns true when it
/// reached a character.
fn luaPhysicsMove(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.physics.move");
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    const entity = entityArg(lua, 1);
    lua.pushBoolean(world.move(entity, vec3Arg(lua, 2)));
    return 1;
}

/// `zigame.physics.jump(entity, speed)` — leave the ground at `speed` m/s on the
/// next step. It sets the upward speed rather than adding to it, and does not
/// check the ground itself: gate it on `is_grounded` for a single jump.
fn luaPhysicsJump(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.physics.jump");
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    const entity = entityArg(lua, 1);
    lua.pushBoolean(world.jump(entity, @floatCast(lua.checkNumber(2))));
    return 1;
}

/// `zigame.physics.is_grounded(entity)` — true while the character stands on
/// something it can walk on, as the solver reported after the last step. Nil
/// (falsy, so `if` just works) when the entity has no `CharacterBody`.
fn luaPhysicsIsGrounded(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    const grounded = world.isGrounded(entityArg(lua, 1)) orelse {
        lua.pushNil();
        return 1;
    };
    lua.pushBoolean(grounded);
    return 1;
}

/// `zigame.physics.crouch(entity, down)` — ask a `CharacterBody` to crouch
/// (true) or to stand up (false), from the next step on: its `crouch` field,
/// sticky. Standing up waits for what is overhead, and then happens by itself.
/// Returns true when it reached a character.
fn luaPhysicsCrouch(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.physics.crouch");
    const self = ScriptRuntime.fromState(lua);
    const body = self.world.getComponentMut(entityArg(lua, 1), core.components.CharacterBody) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    body.crouch = lua.toBoolean(2);
    lua.pushBoolean(true);
    return 1;
}

/// `zigame.physics.is_crouched(entity)` — true while the character's capsule is
/// down: asked to be, or wanting to stand with something overhead. Nil when the
/// entity has no `CharacterBody`.
fn luaPhysicsIsCrouched(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const body = self.world.getComponent(entityArg(lua, 1), core.components.CharacterBody) orelse {
        lua.pushNil();
        return 1;
    };
    lua.pushBoolean(body.isCrouched());
    return 1;
}

/// `zigame.physics.ground(entity)` — **what a character is standing on**:
/// `{grounded = true, entity = 12, normal = {x, y, z}}`, or nil when the entity
/// has no `CharacterBody`.
///
/// `entity` is nil in the air or on something the engine has no entity for, and
/// `normal` is the surface it is resting on — which is what a game asks when it
/// wants to know whether a slope is one it slides down, or which platform to
/// blame. The same facts reach a reaction row as the `landed` / `fell` events.
/// `zigame.physics.joint(entity)` — **a joint as the last step left it**:
/// `{value = 42.5, broken = false}` (a hinge's angle in degrees, a slider's
/// position or a distance joint's length in metres; docs/PHYSICS.md ->
/// "Joints"), or nil when the entity has no `Joint`.
fn luaPhysicsJoint(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const joint = self.world.getComponent(entityArg(lua, 1), core.components.Joint) orelse {
        lua.pushNil();
        return 1;
    };
    lua.createTable(0, 2);
    lua.pushNumber(joint.value);
    lua.setField(-2, "value");
    lua.pushBoolean(joint.broken);
    lua.setField(-2, "broken");
    return 1;
}

/// `zigame.ragdoll.set_pose(root, { ForearmLeft = 90, UpperArmLeft = {0, 45, 0},
/// Head = { angle = 10, strength = 0.5 }, ShinLeft = false })` — **an active
/// ragdoll's pose targets by part name** (docs/PHYSICS.md -> "Active
/// ragdolls"): a number is a hinge's angle in degrees (an elbow, a knee),
/// three numbers a cone's degrees about the part's own axes (a shoulder, a
/// hip, the spine, the neck), a table with `angle` or `degrees` (and
/// `strength`) either, and `false` puts the part back to the rest pose.
fn luaRagdollSetPose(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.ragdoll.set_pose");
    const self = ScriptRuntime.fromState(lua);
    const root = entityArg(lua, 1);
    if (lua.typeOf(2) != .table) raise(lua, "zigame.ragdoll.set_pose: expected a table of part names", .{});
    const table = lua.absIndex(2);
    lua.pushNil();
    while (lua.next(table)) {
        if (lua.typeOf(-2) != .string) raise(lua, "zigame.ragdoll.set_pose: part names must be strings", .{});
        const name = lua.toString(-2) catch unreachable;
        const target = poseTargetArg(lua, lua.getTop());
        physics_mod.ragdoll_pose.setPart(self.world, root, name, target) catch |err| switch (err) {
            error.NoActiveRagdoll => raise(lua, "zigame.ragdoll.set_pose: entity {d} has no ActiveRagdoll", .{root}),
            error.NoSuchPart => raise(lua, "zigame.ragdoll.set_pose: no part named \"{s}\"", .{name}),
            else => raise(lua, "zigame.ragdoll.set_pose: {s}", .{@errorName(err)}),
        };
        lua.pop(1);
    }
    return 0;
}

/// One part's entry of a `set_pose` table (see `luaRagdollSetPose`). Every
/// number is held to `ragdoll_pose.applyJson`'s rules (finite, within 3,600°,
/// a strength of 0 to 4): a NaN angle became a NaN quaternion that aborts Jolt
/// on `IsNormalized()` (2026-11-18).
fn poseTargetArg(lua: *Lua, index: i32) ?core.components.PoseTarget {
    const pose = physics_mod.ragdoll_pose;
    switch (lua.typeOf(index)) {
        .number => return pose.targetFromAngle(poseAngle(lua, lua.toNumber(index) catch 0), 1),
        .boolean, .nil => return null,
        .table => {
            const strength_value = tableNumber(lua, index, "strength") orelse 1;
            if (!std.math.isFinite(strength_value) or strength_value < 0 or strength_value > 4) raise(lua, "zigame.ragdoll.set_pose: a strength is 0 to 4", .{});
            const strength: f32 = @floatCast(strength_value);
            if (tableNumber(lua, index, "angle")) |angle| return pose.targetFromAngle(poseAngle(lua, angle), strength);
            _ = lua.getField(index, "degrees");
            defer lua.pop(1);
            if (lua.typeOf(-1) == .table) {
                const degrees = vec3Arg(lua, lua.getTop());
                return pose.targetFromDegrees(.{ poseAngle(lua, degrees[0]), poseAngle(lua, degrees[1]), poseAngle(lua, degrees[2]) }, strength);
            }
            const degrees = vec3Arg(lua, index);
            return pose.targetFromDegrees(.{ poseAngle(lua, degrees[0]), poseAngle(lua, degrees[1]), poseAngle(lua, degrees[2]) }, strength);
        },
        else => raise(lua, "zigame.ragdoll.set_pose: a part's pose is a number, three numbers, a table or false", .{}),
    }
}

/// An angle in degrees, finite and within 3,600, as f32 (else a Lua error).
fn poseAngle(lua: *Lua, degrees: anytype) f32 {
    const wide: f64 = @floatCast(degrees);
    if (!std.math.isFinite(wide) or @abs(wide) > 3600) raise(lua, "zigame.ragdoll.set_pose: an angle is a finite number of degrees within 3600", .{});
    return @floatCast(wide);
}

/// The `ActiveRagdoll` of the root, or of the skinned character, a
/// `zigame.ragdoll.*` call names.
fn ragdollDoll(lua: *Lua, call: []const u8) *core.components.ActiveRagdoll {
    const self = ScriptRuntime.fromState(lua);
    const root = entityArg(lua, 1);
    return self.world.getComponentMut(core.components.ragdoll_mod.strengthOn(self.world, root), core.components.ActiveRagdoll) orelse raise(lua, "zigame.ragdoll.{s}: entity {d} has no ActiveRagdoll", .{ call, root });
}

/// `zigame.ragdoll.strength(root, 0..2)` — how hard every joint chases its pose.
fn luaRagdollStrength(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.ragdoll.strength");
    const doll = ragdollDoll(lua, "strength");
    doll.strength = @floatCast(std.math.clamp(lua.toNumber(2) catch raise(lua, "zigame.ragdoll.strength: expected a number", .{}), 0, 2));
    return 0;
}

/// `zigame.ragdoll.balance(root, 0..2)` — how hard the pelvis is kept over the feet.
fn luaRagdollBalance(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.ragdoll.balance");
    const doll = ragdollDoll(lua, "balance");
    doll.balance = @floatCast(std.math.clamp(lua.toNumber(2) catch raise(lua, "zigame.ragdoll.balance: expected a number", .{}), 0, 2));
    return 0;
}

/// `zigame.ragdoll.limp(root, true|false)` — go limp, or stand back up.
fn luaRagdollLimp(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.ragdoll.limp");
    const doll = ragdollDoll(lua, "limp");
    doll.limp = lua.toBoolean(2);
    return 0;
}

/// Whether the entity a `zigame.ragdoll.*` call means is gone, as one is that a
/// ray still meets where it lay when an earlier shot of the same tick destroyed
/// it. Nothing is done to it then, and the call answers false.
fn answersGone(self: *ScriptRuntime, lua: *Lua) bool {
    if (self.world.isAlive(entityArg(lua, 1))) return false;
    lua.pushBoolean(false);
    return true;
}

/// The character a `zigame.ragdoll.*` call means by its first argument: the
/// `Ragdoll` on that entity or the nearest below it.
fn fallingCharacter(self: *ScriptRuntime, lua: *Lua, call: []const u8) physics_mod.ragdoll_control.Character {
    const entity = entityArg(lua, 1);
    const library = self.animation_library orelse raise(lua, "zigame.ragdoll.{s}: no models are loaded in this session", .{call});
    return physics_mod.ragdoll_control.of(self.world, library, entity) orelse
        raise(lua, "zigame.ragdoll.{s}: entity {d} has no Ragdoll on a model with a skeleton, nor has anything below it", .{ call, entity });
}

/// The push in the arguments from `first` on: an impulse in kg m/s, then (or
/// nil) the part it hits, by bone, by place (`"head"`, `"left arm"`) or by a
/// hit's `part`, then (or nil) the point in the world. Null with no impulse.
fn pushArgs(lua: *Lua, first: i32, call: []const u8, character: *const physics_mod.ragdoll_control.Character) ?physics_mod.ragdoll_control.Push {
    if (lua.isNoneOrNil(first)) return null;
    if (lua.typeOf(first) != .table) raise(lua, "zigame.ragdoll.{s}: the push is a table like {{x = 0, y = 0, z = -200}}, in kg m/s", .{call});
    var push = physics_mod.ragdoll_control.Push{ .impulse = vec3Arg(lua, first) };
    if (!lua.isNoneOrNil(first + 1)) {
        if (lua.typeOf(first + 1) == .number) {
            const number = lua.checkInteger(first + 1);
            if (number < 0 or number >= character.body.plan.count) raise(lua, "zigame.ragdoll.{s}: it has parts 0 to {d}, not {d}", .{ call, character.body.plan.count - 1, number });
            push.part = @intCast(number);
        } else {
            const name = lua.checkString(first + 1);
            push.part = character.partNamed(name) orelse raise(lua, "zigame.ragdoll.{s}: no part of its body is or holds \"{s}\"", .{ call, name });
        }
    }
    if (!lua.isNoneOrNil(first + 2)) push.point = vec3Arg(lua, first + 2);
    return push;
}

/// `zigame.ragdoll.fall(entity [, push [, part [, point]]])` — **go limp now**,
/// every bone with the speed it had, and pushed: `push` in kg m/s on `part`
/// (a bone, `"head"`, a hit's `part`; without one the pelvis). True when it
/// falls. One that lies already is only pushed.
fn luaRagdollFall(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.ragdoll.fall");
    const self = ScriptRuntime.fromState(lua);
    if (answersGone(self, lua)) return 1;
    const simulation = physicsWorld(self, lua);
    const character = fallingCharacter(self, lua, "fall");
    const push = pushArgs(lua, 2, "fall", &character);
    lua.pushBoolean(physics_mod.ragdoll_control.fall(self.world, simulation, &character, push));
    return 1;
}

/// `zigame.ragdoll.push(entity, push [, part [, point]])` — **hit it**: one
/// that stands rocks where it is hit, and goes down once what hit it lately
/// comes to its `knock_down`; one that lies is moved. True when this push
/// knocked it over. The arguments are `fall`'s.
fn luaRagdollPush(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.ragdoll.push");
    const self = ScriptRuntime.fromState(lua);
    if (answersGone(self, lua)) return 1;
    const simulation = physicsWorld(self, lua);
    const character = fallingCharacter(self, lua, "push");
    const push = pushArgs(lua, 2, "push", &character) orelse raise(lua, "zigame.ragdoll.push: expected a push like {{x = 0, y = 0, z = -40}}, in kg m/s", .{});
    lua.pushBoolean(physics_mod.ragdoll_control.push(self.world, simulation, &character, push));
    return 1;
}

/// `zigame.ragdoll.get_up(entity)` — from where it lies, by the clip for the
/// side it lies on. False when it doesn't lie.
fn luaRagdollGetUp(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.ragdoll.get_up");
    const self = ScriptRuntime.fromState(lua);
    if (answersGone(self, lua)) return 1;
    const character = fallingCharacter(self, lua, "get_up");
    lua.pushBoolean(physics_mod.ragdoll_control.getUp(self.world, &character));
    return 1;
}

/// `zigame.ragdoll.state(entity)` — of a skinned character: `{state, side,
/// settled, no_room, time, position, limp, standing}`, and `strength` and
/// `balance` when it stands by them; of an `ActiveRagdoll`'s root: `{standing,
/// strength, balance, limp}`. Nil without either.
fn luaRagdollState(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const ragdoll_mod = core.components.ragdoll_mod;
    // By value: `createTable` may run a finalizer that grows the store.
    const doll: ?core.components.ActiveRagdoll = if (self.world.getComponent(ragdoll_mod.strengthOn(self.world, entity), core.components.ActiveRagdoll)) |dials| dials.* else null;
    const falls = ragdoll_mod.below(self.world, entity);
    const character: ?core.components.Ragdoll = if (falls) |owner| self.world.getComponent(owner, core.components.Ragdoll).?.* else null;
    if (doll == null and character == null) {
        lua.pushNil();
        return 1;
    }
    lua.createTable(0, 10);
    if (character) |ragdoll| {
        _ = lua.pushString(@tagName(ragdoll.state));
        lua.setField(-2, "state");
        _ = lua.pushString(@tagName(ragdoll.side));
        lua.setField(-2, "side");
        lua.pushBoolean(ragdoll.settled);
        lua.setField(-2, "settled");
        lua.pushBoolean(if (self.physics) |simulation| simulation.lacksRoom(falls.?) else false);
        lua.setField(-2, "no_room");
        lua.pushNumber(ragdoll.time);
        lua.setField(-2, "time");
        pushVec3(lua, ragdoll.position);
        lua.setField(-2, "position");
    }
    lua.pushBoolean(if (character) |ragdoll| ragdoll.state == .limp else doll.?.limp);
    lua.setField(-2, "limp");
    lua.pushBoolean(if (character) |ragdoll| ragdoll.state == .animated else doll.?.standing);
    lua.setField(-2, "standing");
    if (doll) |dials| {
        lua.pushNumber(dials.strength);
        lua.setField(-2, "strength");
        lua.pushNumber(dials.balance);
        lua.setField(-2, "balance");
    }
    return 1;
}

/// `zigame.ragdoll.held(hand)` — entity handle currently held by a `Grab` hand, or nil.
fn luaRagdollHeld(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const grab = self.world.getComponent(entityArg(lua, 1), core.components.Grab) orelse {
        lua.pushNil();
        return 1;
    };
    if (!grab.held or grab.holding == null_entity or !self.world.isAlive(grab.holding)) {
        lua.pushNil();
    } else {
        pushEntityHandle(self, lua, grab.holding);
    }
    return 1;
}

/// `zigame.physics.vehicle(entity)` — **a car's gauges**: `{speed, rpm, gear,
/// wheels_down}` (speed in m/s along its forward, gear negative in reverse;
/// docs/PHYSICS.md -> "Vehicles"), or nil when the entity has no `Vehicle`.
fn luaPhysicsVehicle(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const car = self.world.getComponent(entityArg(lua, 1), core.components.Vehicle) orelse {
        lua.pushNil();
        return 1;
    };
    lua.createTable(0, 4);
    lua.pushNumber(car.speed);
    lua.setField(-2, "speed");
    lua.pushNumber(car.rpm);
    lua.setField(-2, "rpm");
    lua.pushInteger(car.gear);
    lua.setField(-2, "gear");
    lua.pushInteger(@intCast(car.wheels_down));
    lua.setField(-2, "wheels_down");
    return 1;
}

fn luaPhysicsGround(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    const ground = world.groundInfo(entityArg(lua, 1)) orelse {
        lua.pushNil();
        return 1;
    };
    lua.createTable(0, 4);
    lua.pushBoolean(ground.grounded);
    lua.setField(-2, "grounded");
    if (ground.entity == null_entity) {
        lua.pushNil();
    } else {
        pushEntityHandle(self, lua, ground.entity);
    }
    lua.setField(-2, "entity");
    pushVec3(lua, ground.normal);
    lua.setField(-2, "normal");
    // How fast the floor moves under its feet — what physics already carries
    // it at, so a script reads it (an animation, a sound) and never adds it.
    pushVec3(lua, ground.velocity);
    lua.setField(-2, "velocity");
    return 1;
}

/// `zigame.physics.wall(entity)` — `{touching, entity, normal}`, or nil without `CharacterBody`.
fn luaPhysicsWall(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    const wall = world.wallInfo(entityArg(lua, 1)) orelse {
        lua.pushNil();
        return 1;
    };
    lua.createTable(0, 3);
    lua.pushBoolean(wall.touching);
    lua.setField(-2, "touching");
    if (wall.entity == null_entity) {
        lua.pushNil();
    } else {
        pushEntityHandle(self, lua, wall.entity);
    }
    lua.setField(-2, "entity");
    pushVec3(lua, wall.normal);
    lua.setField(-2, "normal");
    return 1;
}

/// `zigame.physics.overlaps(a, b)` — true while the two entities are touching,
/// in either order. The same information the `collision` event carries, for a
/// script that would rather ask than remember.
fn luaPhysicsOverlaps(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const world = physicsWorld(self, lua);
    const first = entityArg(lua, 1);
    const second = entityArg(lua, 2);
    lua.pushBoolean(world.overlaps(first, second));
    return 1;
}

// ─── zigame.audio.* ─────────────────────────────────────────────────────────
// A script that asks for a sound in a session with no audio engine gets
// silence, not an error: unlike physics (where a missing simulation means the
// game is broken and the script should say so), a machine with no working sound
// device should still play the game.

/// Read the `{volume =, pitch =, bus =}` table an audio call takes as its last
/// argument. Missing or nil leaves the defaults.
fn oneShotOptions(lua: *Lua, index: i32) core.audio.OneShotOptions {
    var options = core.audio.OneShotOptions{};
    if (lua.isNoneOrNil(index)) return options;
    const absolute = lua.absIndex(index);
    if (lua.typeOf(absolute) != .table)
        raise(lua, "expected an options table like {{volume = 0.5, bus = \"ui\"}}", .{});
    if (tableNumber(lua, absolute, "volume")) |value| options.volume = @floatCast(value);
    if (tableNumber(lua, absolute, "pitch")) |value| options.pitch = @floatCast(value);
    if (tableNumber(lua, absolute, "min_distance")) |value| options.min_distance = @floatCast(value);
    if (tableNumber(lua, absolute, "max_distance")) |value| options.max_distance = @floatCast(value);
    if (tableNumber(lua, absolute, "rolloff")) |value| options.rolloff = @floatCast(value);
    // The bus is a NAME, and the buffer it is copied into outlives this call
    // because `OneShotOptions.bus` is a slice: it is a `var` in the caller.
    return options;
}

/// The bus name out of an options table, copied into `buffer`. Separate from
/// `oneShotOptions` because the slice has to outlive the options struct, and a
/// caller's stack buffer is the only thing that can hold it.
fn oneShotBus(lua: *Lua, index: i32, buffer: []u8) ?[]const u8 {
    if (lua.isNoneOrNil(index)) return null;
    const absolute = lua.absIndex(index);
    if (lua.typeOf(absolute) != .table) return null;
    return tableString(lua, absolute, "bus", buffer);
}

/// A bus this project has, or a Lua error naming it — a typo must not silently
/// play into the wrong group. Buses are named, not enumerated, since Phase 10:
/// a project declares its own under `"audio"` in `project.json`.
fn checkBus(lua: *Lua, engine: ?*AudioEngine, name: []const u8) []const u8 {
    const sound = engine orelse return name;
    if (sound.busVolume(name) == null) {
        raise(lua, "unknown bus \"{s}\" (sfx, music, ui, voice, master, or one this project declares)", .{name});
    }
    return name;
}

/// A string field of the table at `index`, copied into `buffer`, or null.
///
/// The copy is the point: `getField` runs `__index`, which may hand back a
/// string nothing else holds, and popping it makes it collectable — a slice
/// into it would be a pointer to a value Lua is free to reuse. An over-long
/// value is truncated rather than dropped, so the caller still rejects it by
/// name instead of silently falling back to a default.
pub fn tableString(lua: *Lua, index: i32, key: [:0]const u8, buffer: []u8) ?[]const u8 {
    const kind = lua.getField(index, key);
    defer lua.pop(1);
    if (kind != .string) return null;
    const text = lua.toString(-1) catch return null;
    const copied = @min(text.len, buffer.len);
    @memcpy(buffer[0..copied], text[0..copied]);
    return buffer[0..copied];
}

/// `zigame.audio.play("assets/coin.wav" [, {volume =, pitch =, bus =}])` ->
/// integer handle (`0` on failure / no audio engine), mixed flat (no position).
fn luaAudioPlay(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.audio.play");
    const self = ScriptRuntime.fromState(lua);
    const clip = lua.checkString(1);
    var bus_name: [32]u8 = undefined;
    var options = oneShotOptions(lua, 2);
    if (oneShotBus(lua, 2, &bus_name)) |name| options.bus = checkBus(lua, self.audio, name);
    const handle: u32 = if (self.audio) |engine| engine.playOneShot(clip, options) else 0;
    noteSound(self, clip, options.bus, null);
    lua.pushInteger(handle);
    return 1;
}

/// The `audio_play` trace row for a script's one-shot, written by the host
/// through `sound_hook` — with or without a device, so a play test counts
/// the same sounds on every machine — and its words, if it has some.
fn noteSound(self: *ScriptRuntime, clip: []const u8, bus: []const u8, position: ?core.math.Vec) void {
    if (self.sound_hook) |hook| {
        const entity: ?Entity = if (self.current) |instance| instance.entity else null;
        hook.call(hook.ctx, entity, clip, bus);
    }
    const hook = self.subtitle_hook orelse return;
    hook.heard(hook.ctx, clip, if (position) |at| .{ at[0], at[1], at[2] } else null);
}

/// `zigame.audio.play_at("assets/hit.wav", {x, y, z} [, opts])` -> integer handle,
/// spatialised at a world position.
fn luaAudioPlayAt(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.audio.play_at");
    const self = ScriptRuntime.fromState(lua);
    const clip = lua.checkString(1);
    const position = vec3Arg(lua, 2);
    const options_index: i32 = if (lua.typeOf(2) == .number) 5 else 3;
    var bus_name: [32]u8 = undefined;
    var options = oneShotOptions(lua, options_index);
    if (oneShotBus(lua, options_index, &bus_name)) |name| options.bus = checkBus(lua, self.audio, name);
    options.position = position;
    const handle: u32 = if (self.audio) |engine| engine.playOneShot(clip, options) else 0;
    noteSound(self, clip, options.bus, position);
    lua.pushInteger(handle);
    return 1;
}

fn soundHandleArg(lua: *Lua, index: i32) u32 {
    const raw = lua.checkInteger(index);
    return std.math.cast(u32, raw) orelse 0;
}

fn luaAudioStop(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.audio.stop");
    const self = ScriptRuntime.fromState(lua);
    const handle = soundHandleArg(lua, 1);
    lua.pushBoolean(if (self.audio) |engine| engine.stopSound(handle) else false);
    return 1;
}

fn luaAudioSetPaused(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.audio.set_paused");
    const self = ScriptRuntime.fromState(lua);
    const handle = soundHandleArg(lua, 1);
    const paused = lua.toBoolean(2);
    lua.pushBoolean(if (self.audio) |engine| engine.setSoundPaused(handle, paused) else false);
    return 1;
}

fn luaAudioSetVolume(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.audio.set_volume");
    const self = ScriptRuntime.fromState(lua);
    const handle = soundHandleArg(lua, 1);
    const volume: f32 = @floatCast(lua.checkNumber(2));
    lua.pushBoolean(if (self.audio) |engine| engine.setSoundVolume(handle, volume) else false);
    return 1;
}

fn luaAudioSetPitch(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.audio.set_pitch");
    const self = ScriptRuntime.fromState(lua);
    const handle = soundHandleArg(lua, 1);
    const pitch: f32 = @floatCast(lua.checkNumber(2));
    lua.pushBoolean(if (self.audio) |engine| engine.setSoundPitch(handle, pitch) else false);
    return 1;
}

fn luaAudioSetPosition(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.audio.set_position");
    const self = ScriptRuntime.fromState(lua);
    const handle = soundHandleArg(lua, 1);
    const pos = vec3Arg(lua, 2);
    lua.pushBoolean(if (self.audio) |engine| engine.setSoundPosition(handle, pos) else false);
    return 1;
}

fn luaAudioIsPlaying(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const handle = soundHandleArg(lua, 1);
    lua.pushBoolean(if (self.audio) |engine| engine.isSoundPlaying(handle) else false);
    return 1;
}

/// `zigame.audio.stop_all()` — cut every sound, including the ones components
/// own. They come back on the next tick unless their source is gone too.
fn luaAudioStopAll(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.audio.stop_all");
    const self = ScriptRuntime.fromState(lua);
    if (self.audio) |engine| engine.stopAll();
    return 0;
}

/// `zigame.audio.set_bus_volume("music", 0.3)` — the mixer sliders.
fn luaAudioSetBusVolume(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.audio.set_bus_volume");
    const self = ScriptRuntime.fromState(lua);
    const bus = checkBus(lua, self.audio, lua.checkString(1));
    const volume: f32 = @floatCast(lua.checkNumber(2));
    if (self.audio) |engine| _ = engine.setBusVolume(bus, volume);
    return 0;
}

/// `zigame.audio.get_bus_volume("music")` -> current linear bus volume or nil.
fn luaAudioGetBusVolume(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const engine = self.audio orelse {
        lua.pushNil();
        return 1;
    };
    const volume = engine.busVolume(lua.checkString(1)) orelse {
        lua.pushNil();
        return 1;
    };
    lua.pushNumber(volume);
    return 1;
}

/// `zigame.audio.set_bus_paused("sfx", true)` -> bool.
fn luaAudioSetBusPaused(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.audio.set_bus_paused");
    const self = ScriptRuntime.fromState(lua);
    const bus = checkBus(lua, self.audio, lua.checkString(1));
    const paused = lua.toBoolean(2);
    lua.pushBoolean(if (self.audio) |engine| engine.setBusPaused(bus, paused) else false);
    return 1;
}

/// `zigame.audio.is_bus_paused("sfx")` -> bool.
fn luaAudioIsBusPaused(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const bus = lua.checkString(1);
    lua.pushBoolean(if (self.audio) |engine| engine.isBusPaused(bus) else false);
    return 1;
}

/// `zigame.particles.burst(entity)` — fire the entity's `ParticleEmitter.burst`
/// count right now, regardless of `playing` (a coin pickup, an impact). A no-op
/// (not an error) on an entity with no `ParticleEmitter` or a `burst` of 0.
fn luaParticlesBurst(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.particles.burst");
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    core.particles.burst(self.world, entity);
    return 0;
}

/// `zigame.particles.burst_at(entity, pos [, count])` — emit particles at a world point.
fn luaParticlesBurstAt(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.particles.burst_at");
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const pos = vec3Arg(lua, 2);
    const count_idx: i32 = if (lua.typeOf(2) == .number) 5 else 3;
    const count: u32 = if (lua.isNoneOrNil(count_idx)) 0 else blk: {
        const raw = lua.checkInteger(count_idx);
        break :blk std.math.cast(u32, @max(0, raw)) orelse 0;
    };
    core.particles.burstAt(self.world, entity, pos, count);
    return 0;
}

/// `zigame.particles.clear(entity)` — clear all live particles on `entity`.
fn luaParticlesClear(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.particles.clear");
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    core.particles.clear(self.world, entity);
    return 0;
}

/// `zigame.particles.count(entity)` -> integer live CPU particle count.
fn luaParticlesCount(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    lua.pushInteger(@intCast(core.particles.aliveCount(self.world, entity)));
    return 1;
}

// ─── zigame.crowd.* ─────────────────────────────────────────────────────────
// The rows of a `Crowd` (docs/SCALE.md → "Gameplay queries"). A session with no
// crowds, or an entity without a `Crowd`, answers nothing rather than failing:
// a turret script keeps running when the wave is over.

const Crowds = core.crowd.Crowds;
const CrowdSim = core.crowd.Simulation;

/// The crowd on the entity at `index`, or null (no session, no `Crowd`).
///
/// Take it after the binding's last argument that is a table: reading one
/// runs its `__index`, which may remove a Crowd and make another binding
/// sync, and the sync frees the simulation this returned.
/// A binding that answers early without a crowd asks `hasCrowd` first.
fn crowdArg(self: *ScriptRuntime, lua: *Lua, index: i32) ?*CrowdSim {
    const crowds = self.crowds orelse return null;
    const entity = entityArg(lua, index);
    if (crowds.instanceOf(entity)) |instance| return &instance.sim;
    // The table may not have caught up with a component a script just added
    // — but a read-only line (a watch, the agent's `eval`) makes nothing:
    // making the crowd is a change the console's sandbox check would (and
    // did) catch as a hole.
    if (self.read_only) return null;
    crowds.sync(self.world) catch return null;
    const instance = crowds.instanceOf(entity) orelse return null;
    return &instance.sim;
}

/// Whether the entity at `index` has a crowd (`crowdArg`, pointer dropped).
fn hasCrowd(self: *ScriptRuntime, lua: *Lua, index: i32) bool {
    return crowdArg(self, lua, index) != null;
}

/// A crowd's ground-plane point out of a `{x, y, z}` table (or three numbers).
fn crowdPoint(lua: *Lua, index: i32) [3]f32 {
    const value = vec3Arg(lua, index);
    return .{ value[0], value[1], value[2] };
}

fn optionalNumber(lua: *Lua, index: i32, default: f32) f32 {
    if (lua.isNoneOrNil(index)) return default;
    return @floatCast(lua.checkNumber(index));
}

/// Push one unit's row as `{id, x, y, z, health}`.
fn pushCrowdUnit(lua: *Lua, sim: *const CrowdSim, row: u32) void {
    pushCrowdRow(lua, sim.units.row(row));
}

/// Push a unit row already copied out of the simulation: the table is an
/// allocation, which may run a finalizer that frees the simulation.
fn pushCrowdRow(lua: *Lua, unit: core.crowd.units.Row) void {
    lua.createTable(0, 5);
    lua.pushInteger(@intCast(unit.id));
    lua.setField(-2, "id");
    lua.pushNumber(unit.x);
    lua.setField(-2, "x");
    lua.pushNumber(unit.y);
    lua.setField(-2, "y");
    lua.pushNumber(unit.z);
    lua.setField(-2, "z");
    lua.pushNumber(unit.health);
    lua.setField(-2, "health");
}

/// Most rows one query answers, whatever `max` asks.
const crowd_query_cap: u32 = 4096;

/// Push the units in `shape` as an array of rows, at most `max` of them.
/// A crowd query's `max` argument (64 when absent), clamped to the query's
/// cap: a 64-bit Lua integer past `u32` panicked `@intCast`, in read-only
/// `eval` too (2026-11-18).
fn crowdQueryMax(lua: *Lua, index: i32) u32 {
    if (lua.isNoneOrNil(index)) return 64;
    const asked = lua.checkInteger(index);
    return @intCast(std.math.clamp(asked, 0, @as(@TypeOf(asked), crowd_query_cap)));
}

fn pushCrowdUnits(self: *ScriptRuntime, lua: *Lua, sim: *const CrowdSim, shape: core.crowd.Shape, max: u32) i32 {
    // Every unit copied out before the first table: each table is an
    // allocation, which may run a `__gc` finalizer that syncs the crowds and
    // frees `sim`.
    const units = crowdUnits(self.allocator, sim, shape, max) catch raise(lua, "out of memory", .{});
    const handover = Handover.from(lua, &units, pushCrowdRows);
    self.allocator.free(units);
    return handover.results(lua);
}

/// The units in `shape`, at most `max` of them; the caller's to free.
fn crowdUnits(allocator: std.mem.Allocator, sim: *const CrowdSim, shape: core.crowd.Shape, max: u32) error{OutOfMemory}![]core.crowd.units.Row {
    const rows = try allocator.alloc(u32, @min(max, crowd_query_cap));
    defer allocator.free(rows);
    const written = core.crowd.queries.collect(sim, shape, rows, null);
    const units = try allocator.alloc(core.crowd.units.Row, written);
    for (rows[0..written], units) |row, *unit| unit.* = sim.units.row(row);
    return units;
}

fn pushCrowdRows(lua: *Lua, units: *const []core.crowd.units.Row) i32 {
    lua.createTable(@intCast(units.len), 0);
    for (units.*, 1..) |unit, index| {
        pushCrowdRow(lua, unit);
        lua.setIndexRaw(-2, @intCast(index));
    }
    return 1;
}

/// `zigame.crowd.count(entity)` — live units, 0 without a crowd.
fn luaCrowdCount(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const sim = crowdArg(self, lua, 1) orelse {
        lua.pushInteger(0);
        return 1;
    };
    lua.pushInteger(@intCast(sim.aliveCount()));
    return 1;
}

/// `zigame.crowd.spawn(entity, count [, {x, y, z} [, radius]])` — units in a
/// disc (at the crowd entity when no point is given); how many fit.
fn luaCrowdSpawn(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.crowd.spawn");
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    if (!hasCrowd(self, lua, 1)) {
        lua.pushInteger(0);
        return 1;
    }
    const asked = lua.checkInteger(2);
    if (asked < 0) raise(lua, "count is 0 or more", .{});
    const count: u32 = std.math.cast(u32, asked) orelse std.math.maxInt(u32);
    const centre: [3]f32 = if (lua.isNoneOrNil(3)) blk: {
        const origin = core.world_matrices.positionOf(self.world, entity);
        break :blk .{ origin[0], origin[1], origin[2] };
    } else crowdPoint(lua, 3);
    const radius = optionalNumber(lua, 4, 0);
    if (!(radius >= 0)) raise(lua, "radius is metres, 0 or more", .{});
    const sim = crowdArg(self, lua, 1) orelse {
        lua.pushInteger(0);
        return 1;
    };
    lua.pushInteger(@intCast(sim.spawn(count, centre, radius)));
    return 1;
}

/// `zigame.crowd.in_radius(entity, {x, y, z}, radius [, max])` — the rows
/// within `radius` on the ground plane, an array of `{id, x, y, z, health}`.
fn luaCrowdInRadius(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    if (!hasCrowd(self, lua, 1)) {
        lua.newTable();
        return 1;
    }
    const centre = crowdPoint(lua, 2);
    const radius: f32 = @floatCast(lua.checkNumber(3));
    const max: u32 = crowdQueryMax(lua, 4);
    const sim = crowdArg(self, lua, 1) orelse {
        lua.newTable();
        return 1;
    };
    return pushCrowdUnits(self, lua, sim, .{ .sphere = .{ .centre = centre, .radius = radius } }, max);
}

/// `zigame.crowd.in_cone(entity, {x, y, z}, {x, z}, radius, angle_degrees [, max])`
/// — the rows within `radius` of the apex and `angle_degrees / 2` either side
/// of the direction (`{x, y, z}` works too; y is ignored).
fn luaCrowdInCone(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    if (!hasCrowd(self, lua, 1)) {
        lua.newTable();
        return 1;
    }
    const apex = crowdPoint(lua, 2);
    const facing = coneDirection(lua, 3);
    const radius: f32 = @floatCast(lua.checkNumber(4));
    const degrees: f32 = @floatCast(lua.checkNumber(5));
    const max: u32 = crowdQueryMax(lua, 6);
    const sim = crowdArg(self, lua, 1) orelse {
        lua.newTable();
        return 1;
    };
    const half_angle_cos = @cos(core.math.toRadians(@min(@max(degrees, 0), 360)) * 0.5);
    return pushCrowdUnits(self, lua, sim, .{ .cone = .{ .apex = apex, .direction = facing, .radius = radius, .half_angle_cos = half_angle_cos } }, max);
}

/// A `{x, z}`, `{x, y, z}` or `{x =, z =}` direction on the ground plane.
fn coneDirection(lua: *Lua, index: i32) [2]f32 {
    const absolute = lua.absIndex(index);
    if (lua.typeOf(absolute) != .table) raise(lua, "expected a direction table like {{x = 1, z = 0}}", .{});
    const named_x = tableNumber(lua, absolute, "x");
    const named_z = tableNumber(lua, absolute, "z");
    if (named_x != null or named_z != null) return .{ @floatCast(named_x orelse 0), @floatCast(named_z orelse 0) };
    const first = tableIndexNumber(lua, absolute, 1) orelse 0;
    const third = tableIndexNumber(lua, absolute, 3);
    const second = tableIndexNumber(lua, absolute, 2) orelse 0;
    // Two numbers are x and z; three are x, y, z.
    return .{ @floatCast(first), @floatCast(third orelse second) };
}

/// `zigame.crowd.count_in(entity, {x, y, z}, {x, y, z})` — live units inside
/// the box between two corners on the ground plane.
fn luaCrowdCountIn(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    if (!hasCrowd(self, lua, 1)) {
        lua.pushInteger(0);
        return 1;
    }
    const first = crowdPoint(lua, 2);
    const second = crowdPoint(lua, 3);
    const sim = crowdArg(self, lua, 1) orelse {
        lua.pushInteger(0);
        return 1;
    };
    const shape = core.crowd.Shape{ .box = .{
        .min = .{ @min(first[0], second[0]), @min(first[2], second[2]) },
        .max = .{ @max(first[0], second[0]), @max(first[2], second[2]) },
    } };
    lua.pushInteger(@intCast(core.crowd.queries.count(sim, shape)));
    return 1;
}

/// `zigame.crowd.raycast(entity, origin, direction, max_distance [, hit_radius])`
/// — the first unit along a ray on the ground plane, or nil.
fn luaCrowdRaycast(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    if (!hasCrowd(self, lua, 1)) {
        lua.pushNil();
        return 1;
    }
    const origin = crowdPoint(lua, 2);
    const facing = coneDirection(lua, 3);
    const max_distance = optionalNumber(lua, 4, 1000);
    const hit_radius_asked: ?f32 = if (lua.isNoneOrNil(5)) null else optionalNumber(lua, 5, 0);
    const sim = crowdArg(self, lua, 1) orelse {
        lua.pushNil();
        return 1;
    };
    const hit_radius = hit_radius_asked orelse sim.settings.radius;
    const row = core.crowd.queries.raycast(sim, .{ origin[0], origin[2] }, facing, max_distance, hit_radius) orelse {
        lua.pushNil();
        return 1;
    };
    pushCrowdUnit(lua, sim, row);
    return 1;
}

/// `zigame.crowd.damage(entity, {x, y, z}, radius [, amount])` — hurt every
/// unit in the radius (`amount` 0 or omitted kills); how many were hit. The
/// dead are reaped, and their `crowd_death` rows written, by this frame's
/// crowd step.
fn luaCrowdDamage(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.crowd.damage");
    const self = ScriptRuntime.fromState(lua);
    if (!hasCrowd(self, lua, 1)) {
        lua.pushInteger(0);
        return 1;
    }
    const centre = crowdPoint(lua, 2);
    const radius: f32 = @floatCast(lua.checkNumber(3));
    const amount = optionalNumber(lua, 4, 0);
    const sim = crowdArg(self, lua, 1) orelse {
        lua.pushInteger(0);
        return 1;
    };
    lua.pushInteger(@intCast(core.crowd.queries.damage(sim, .{ .sphere = .{ .centre = centre, .radius = radius } }, amount)));
    return 1;
}

/// `zigame.crowd.kill(entity, id)` — kill one unit by id; false when there is
/// no such live unit.
fn luaCrowdKill(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.crowd.kill");
    const self = ScriptRuntime.fromState(lua);
    const sim = crowdArg(self, lua, 1) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const id = std.math.cast(u32, lua.checkInteger(2)) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(core.crowd.queries.kill(sim, id));
    return 1;
}

/// `zigame.crowd.damage_unit(entity, id [, amount])` — deal `amount` damage
/// (0 or omitted kills) to a single unit by stable id.
fn luaCrowdDamageUnit(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.crowd.damage_unit");
    const self = ScriptRuntime.fromState(lua);
    const sim = crowdArg(self, lua, 1) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const id = std.math.cast(u32, lua.checkInteger(2)) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const amount = optionalNumber(lua, 3, 0);
    lua.pushBoolean(core.crowd.queries.damageUnit(sim, id, amount));
    return 1;
}

/// `zigame.crowd.clear(entity)` — remove all live units immediately without
/// emitting death records; returns the count removed.
fn luaCrowdClear(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.crowd.clear");
    const self = ScriptRuntime.fromState(lua);
    const sim = crowdArg(self, lua, 1) orelse {
        lua.pushInteger(0);
        return 1;
    };
    lua.pushInteger(@intCast(core.crowd.queries.clear(sim)));
    return 1;
}

/// Extract an XZ coordinate pair from `{x=, z=}`, `{x, y, z}`, `(x, z)`, or `(x, y, z)`.
fn crowdXzArg(lua: *Lua, index: i32) [2]f32 {
    const abs_idx = lua.absIndex(index);
    if (lua.typeOf(abs_idx) == .table) {
        const named_x = tableNumber(lua, abs_idx, "x");
        const named_z = tableNumber(lua, abs_idx, "z");
        if (named_x != null or named_z != null) {
            return .{ @floatCast(named_x orelse 0), @floatCast(named_z orelse 0) };
        }
        const first = tableIndexNumber(lua, abs_idx, 1) orelse 0;
        const third = tableIndexNumber(lua, abs_idx, 3);
        const second = tableIndexNumber(lua, abs_idx, 2) orelse 0;
        return .{ @floatCast(first), @floatCast(third orelse second) };
    }
    const px: f32 = @floatCast(lua.checkNumber(abs_idx));
    if (lua.typeOf(abs_idx + 2) == .number) {
        const pz: f32 = @floatCast(lua.checkNumber(abs_idx + 2));
        return .{ px, pz };
    }
    const pz: f32 = @floatCast(lua.checkNumber(abs_idx + 1));
    return .{ px, pz };
}

/// `zigame.crowd.set_target(entity, pos_or_nil)` — override (or clear with nil)
/// a crowd's flow-field target directly from Lua.
fn luaCrowdSetTarget(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.crowd.set_target");
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    _ = crowdArg(self, lua, 1) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const crowds = self.crowds orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const target: ?[2]f32 = if (lua.isNoneOrNil(2)) null else crowdXzArg(lua, 2);
    lua.pushBoolean(crowds.setManualTarget(entity, target));
    return 1;
}

/// `zigame.crowd.flow_at(entity, pos)` — sample the flow-field steering direction
/// `{x, z}` at a world XZ point, or nil outside the field.
fn luaCrowdFlowAt(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    if (!hasCrowd(self, lua, 1)) {
        lua.pushNil();
        return 1;
    }
    const pt = crowdXzArg(lua, 2);
    const sim = crowdArg(self, lua, 1) orelse {
        lua.pushNil();
        return 1;
    };
    const cell = sim.field.cellOf(pt[0], pt[1]) orelse {
        lua.pushNil();
        return 1;
    };
    const dir = sim.field.directionAt(cell);
    lua.createTable(0, 2);
    lua.pushNumber(dir[0]);
    lua.setField(-2, "x");
    lua.pushNumber(dir[1]);
    lua.setField(-2, "z");
    return 1;
}

/// `zigame.crowd.unit(entity, id)` — one unit's `{id, x, y, z, health}`, or nil.
fn luaCrowdUnit(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const sim = crowdArg(self, lua, 1) orelse {
        lua.pushNil();
        return 1;
    };
    const id = std.math.cast(u32, lua.checkInteger(2)) orelse {
        lua.pushNil();
        return 1;
    };
    const row = sim.units.indexOfId(id) orelse {
        lua.pushNil();
        return 1;
    };
    if (!sim.units.isAlive(row)) {
        lua.pushNil();
        return 1;
    }
    pushCrowdUnit(lua, sim, row);
    return 1;
}

/// `zigame.crowd.nearest(entity, {x, y, z}, radius)` — the nearest live unit
/// within `radius` on the ground plane as `{id, x, y, z, health}`, or nil:
/// what a turret aims at.
fn luaCrowdNearest(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    if (!hasCrowd(self, lua, 1)) {
        lua.pushNil();
        return 1;
    }
    const centre = crowdPoint(lua, 2);
    const radius: f32 = @floatCast(lua.checkNumber(3));
    if (!(radius >= 0)) raise(lua, "radius is metres, 0 or more", .{});
    const sim = crowdArg(self, lua, 1) orelse {
        lua.pushNil();
        return 1;
    };
    const row = core.crowd.queries.nearest(sim, .{ centre[0], centre[2] }, radius) orelse {
        lua.pushNil();
        return 1;
    };
    pushCrowdUnit(lua, sim, row);
    return 1;
}

/// `zigame.crowd.stats(entity)` — `{alive, capacity, spawned, died}` over the
/// crowd's life (all 0 without a crowd): a wave counter's and a score's numbers.
fn luaCrowdStats(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const sim = crowdArg(self, lua, 1);
    // Read before `createTable`, which may run a finalizer that frees `sim`.
    const alive: i64 = if (sim) |crowd| @intCast(crowd.aliveCount()) else 0;
    const capacity: i64 = if (sim) |crowd| @intCast(crowd.settings.capacity) else 0;
    const spawned: i64 = if (sim) |crowd| @intCast(crowd.spawned_total) else 0;
    const died: i64 = if (sim) |crowd| @intCast(crowd.deaths_total) else 0;
    lua.createTable(0, 4);
    lua.pushInteger(alive);
    lua.setField(-2, "alive");
    lua.pushInteger(capacity);
    lua.setField(-2, "capacity");
    lua.pushInteger(spawned);
    lua.setField(-2, "spawned");
    lua.pushInteger(died);
    lua.setField(-2, "died");
    return 1;
}

/// Build the table a `"collision"` event carries: `{a, b, began, point, normal}`
/// with `a`/`b` as entity handles. Called by `ScriptRuntime.queueCollision`
/// between the physics step and `update`.
/// `zigame.vars.get(name)` -> the number, the word or the flag, or nil when the
/// scene does not declare it.
fn luaVarsGet(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const name = lua.checkString(1);
    const table = variables_mod.tableConst(self.world) orelse {
        lua.pushNil();
        return 1;
    };
    const row = table.get(name) orelse {
        lua.pushNil();
        return 1;
    };
    switch (row.kind) {
        .number => lua.pushNumber(row.number),
        .text => _ = lua.pushString(row.getText()),
        .flag => lua.pushBoolean(row.flag),
    }
    return 1;
}

/// `zigame.vars.set(name, value)` -> the value written. A name the scene does
/// not declare is an error naming it, not a new variable: the scene's table is
/// the list of what this game has, and a typo must not quietly join it.
fn luaVarsSet(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.vars.set");
    const self = ScriptRuntime.fromState(lua);
    const name = lua.checkString(1);
    const change = switch (lua.typeOf(2)) {
        .number => variables_mod.setNumber(self.world, name, lua.toNumber(2) catch 0),
        .string => variables_mod.setText(self.world, name, lua.toString(2) catch ""),
        .boolean => variables_mod.setFlag(self.world, name, lua.toBoolean(2)),
        else => raise(lua, "zigame.vars.set needs a number, a string or a boolean", .{}),
    };
    noteVariableChange(self, lua, name, change);
    lua.pushValue(2);
    return 1;
}

/// `zigame.vars.add(name, delta)` -> the new value.
fn luaVarsAdd(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.vars.add");
    const self = ScriptRuntime.fromState(lua);
    const name = lua.checkString(1);
    const delta = lua.checkNumber(2);
    const change = variables_mod.addNumber(self.world, name, delta);
    noteVariableChange(self, lua, name, change);
    lua.pushNumber(change.?.number);
    return 1;
}

/// Raise when the write found nothing, and otherwise put the change on the
/// engine bus, so a `variable` reaction row, `zigame.on("variable")` and the event
/// trace see a script's write as they see a reaction's (one frame later: the
/// scripts run after the reactions). A write of the value it held is no change.
fn noteVariableChange(self: *ScriptRuntime, lua: *Lua, name: []const u8, change: ?variables_mod.Change) void {
    const applied = change orelse {
        if (variables_mod.tableConst(self.world) == null) {
            raise(lua, "this scene has no Variables component (add one to a Game entity)", .{});
        }
        raise(lua, "no game variable called \"{s}\"", .{name});
    };
    if (!applied.different) return;
    if (self.bus) |bus| bus.noteWritten(name, applied.entity, applied.number);
}

/// The Lua payload of an engine event: both parties as entity handles, the
/// number, and the event's own name.
pub fn pushGameEventPayload(self: *ScriptRuntime, lua: *Lua, event: *const game_events.Event) void {
    lua.createTable(0, 4);
    pushEntityHandle(self, lua, event.source);
    lua.setField(-2, "source");
    if (event.other == null_entity or !self.world.isAlive(event.other)) {
        lua.pushNil();
    } else pushEntityHandle(self, lua, event.other);
    lua.setField(-2, "other");
    lua.pushNumber(event.number);
    lua.setField(-2, "value");
    _ = lua.pushString(event.topic());
    lua.setField(-2, "event");
    if (event.predicted) {
        lua.pushBoolean(true);
        lua.setField(-2, "predicted");
    }
}

pub fn pushCollisionPayload(self: *ScriptRuntime, lua: *Lua, event: CollisionEvent) void {
    lua.createTable(0, 7);
    pushEntityHandle(self, lua, event.a);
    lua.setField(-2, "a");
    pushEntityHandle(self, lua, event.b);
    lua.setField(-2, "b");
    lua.pushBoolean(event.began);
    lua.setField(-2, "began");
    pushVec3(lua, event.point);
    lua.setField(-2, "point");
    pushVec3(lua, event.normal);
    lua.setField(-2, "normal");
    lua.pushNumber(event.impulse);
    lua.setField(-2, "impulse");
    lua.pushBoolean(event.is_trigger);
    lua.setField(-2, "is_trigger");
}

/// Build the table a `"net_message"` event carries: `{from_slot, peer, topic, data}`.
pub fn pushNetMessagePayload(lua: *Lua, from_slot: u8, peer: u8, topic: []const u8, data: []const u8) void {
    lua.createTable(0, 4);
    lua.pushInteger(from_slot);
    lua.setField(-2, "from_slot");
    lua.pushInteger(peer);
    lua.setField(-2, "peer");
    _ = lua.pushString(topic);
    lua.setField(-2, "topic");
    _ = lua.pushString(data);
    lua.setField(-2, "data");
}

// ─── zigame.net.* (docs/NETWORKING.md -> "Lua API") ────────────────────────

fn netInfoOf(self: *ScriptRuntime) ScriptRuntime.NetInfo {
    const hook = self.net_hook orelse return .{};
    return hook.info(hook.ctx);
}

fn luaNetIsNetworked(lua: *Lua) i32 {
    lua.pushBoolean(netInfoOf(ScriptRuntime.fromState(lua)).networked);
    return 1;
}

fn luaNetIsHost(lua: *Lua) i32 {
    const info = netInfoOf(ScriptRuntime.fromState(lua));
    lua.pushBoolean(!info.networked or info.is_host);
    return 1;
}

fn luaNetRole(lua: *Lua) i32 {
    const info = netInfoOf(ScriptRuntime.fromState(lua));
    if (!info.networked) {
        _ = lua.pushString("offline");
    } else if (info.is_host) {
        _ = lua.pushString("host");
    } else {
        _ = lua.pushString("client");
    }
    return 1;
}

fn luaNetModel(lua: *Lua) i32 {
    const info = netInfoOf(ScriptRuntime.fromState(lua));
    if (!info.networked or info.model.len == 0) {
        lua.pushNil();
    } else {
        _ = lua.pushString(info.model);
    }
    return 1;
}

fn luaNetState(lua: *Lua) i32 {
    _ = lua.pushString(@tagName(netInfoOf(ScriptRuntime.fromState(lua)).state));
    return 1;
}

fn luaNetNote(lua: *Lua) i32 {
    const note = netInfoOf(ScriptRuntime.fromState(lua)).note;
    if (note.len == 0) lua.pushNil() else _ = lua.pushString(note);
    return 1;
}

fn luaSteamPlayer(lua: *Lua) i32 {
    if (comptime !@import("../project/steam_settings.zig").enabled) {
        lua.createTable(0, 2);
        lua.pushBoolean(false);
        lua.setField(-2, "ready");
        _ = lua.pushString(if (@import("builtin").cpu.arch.isWasm()) "Steam is not available in a browser" else "This build has no Steam runtime support");
        lua.setField(-2, "reason");
        return 1;
    }
    const info = ScriptRuntime.fromState(lua).steam_info;
    lua.createTable(0, 4);
    lua.pushBoolean(info != null and info.?.reason == null);
    lua.setField(-2, "ready");
    if (info) |current| {
        if (current.reason) |reason| {
            _ = lua.pushString(reason);
            lua.setField(-2, "reason");
        } else {
            _ = lua.pushString(current.id[0..current.id_len]);
            lua.setField(-2, "id");
            _ = lua.pushString(current.name[0..current.name_len]);
            lua.setField(-2, "name");
        }
    } else {
        _ = lua.pushString("Steam is inactive in this session");
        lua.setField(-2, "reason");
    }
    return 1;
}

fn luaNetLocalSlot(lua: *Lua) i32 {
    lua.pushInteger(netInfoOf(ScriptRuntime.fromState(lua)).local_slot);
    return 1;
}

fn luaNetPeerCount(lua: *Lua) i32 {
    lua.pushInteger(netInfoOf(ScriptRuntime.fromState(lua)).players);
    return 1;
}

fn luaNetRtt(lua: *Lua) i32 {
    lua.pushNumber(netInfoOf(ScriptRuntime.fromState(lua)).rtt_ms);
    return 1;
}

fn luaNetPlayers(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const hook = self.net_hook orelse {
        lua.createTable(0, 0);
        return 1;
    };
    var rows: [8]ScriptRuntime.NetPeerRow = undefined;
    const count = hook.peers(hook.ctx, &rows);
    lua.createTable(@intCast(count), 0);
    for (rows[0..count], 1..) |row, index| {
        lua.createTable(0, 3);
        lua.pushInteger(row.peer);
        lua.setField(-2, "peer");
        lua.pushInteger(row.slot);
        lua.setField(-2, "slot");
        lua.pushNumber(row.rtt_ms);
        lua.setField(-2, "rtt_ms");
        lua.setIndexRaw(-2, @intCast(index));
    }
    return 1;
}

/// `zigame.net.send(target_slot, topic, payload)` -> bool.
fn luaNetSend(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.net.send");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.net_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const slot_int = lua.checkInteger(1);
    const target_slot: u8 = std.math.cast(u8, slot_int) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const topic = lua.checkString(2);
    const data: []const u8 = if (lua.isNoneOrNil(3)) "" else lua.checkString(3);
    lua.pushBoolean(hook.send(hook.ctx, target_slot, topic, data));
    return 1;
}

/// `zigame.net.broadcast(topic, payload)` -> bool.
fn luaNetBroadcast(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.net.broadcast");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.net_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const topic = lua.checkString(1);
    const data: []const u8 = if (lua.isNoneOrNil(2)) "" else lua.checkString(2);
    lua.pushBoolean(hook.send(hook.ctx, 0, topic, data));
    return 1;
}

/// `zigame.net.host(port [, {model="state_sync", players=2, max_players=8}])` -> bool.
fn luaNetHost(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.net.host");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.net_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const port_int = if (lua.isNoneOrNil(1)) 4242 else lua.checkInteger(1);
    const port: u16 = std.math.cast(u16, port_int) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    var model: []const u8 = "state_sync";
    var model_buffer: [64]u8 = undefined;
    var expected: u8 = 2;
    var max_players: u8 = 0;
    if (!lua.isNoneOrNil(2) and lua.typeOf(2) == .table) {
        const abs = lua.absIndex(2);
        // Copied: the popped string is collectable, and the next `getField`
        // may run an `__index` that finishes a collection.
        if (tableString(lua, abs, "model", &model_buffer)) |name| model = name;
        if (tableNumber(lua, abs, "players")) |num| expected = @intFromFloat(std.math.clamp(num, 1, 8));
        if (tableNumber(lua, abs, "max_players")) |num| max_players = @intFromFloat(std.math.clamp(num, 0, 8));
    }
    lua.pushBoolean(hook.host(hook.ctx, port, model, expected, max_players));
    return 1;
}

/// `zigame.net.join(address [, {model=...}])` -> bool. No model plays the
/// host's, which its welcome names.
fn luaNetJoin(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.net.join");
    const self = ScriptRuntime.fromState(lua);
    const hook = self.net_hook orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const address = lua.checkString(1);
    var model: []const u8 = "";
    var model_buffer: [64]u8 = undefined;
    if (!lua.isNoneOrNil(2) and lua.typeOf(2) == .table) {
        const abs = lua.absIndex(2);
        // Copied, as in `net.host`: a popped string is Lua's to collect.
        if (tableString(lua, abs, "model", &model_buffer)) |name| model = name;
    }
    lua.pushBoolean(hook.join(hook.ctx, address, model));
    return 1;
}

/// `zigame.net.leave()` — leave the live multiplayer session.
fn luaNetLeave(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.net.leave");
    const self = ScriptRuntime.fromState(lua);
    if (self.net_hook) |hook| hook.leave(hook.ctx);
    return 0;
}

// ─── zigame.fight.* (docs/FIGHTING.md -> "Scripting") ──────────────────────

/// Push a rich fight event payload table onto the Lua stack for `zigame.on`.
pub fn pushFightEventPayload(
    self: *ScriptRuntime,
    lua: *Lua,
    stage: Entity,
    attacker: Entity,
    defender: Entity,
    event: core.fighting.match.Event,
    move_name: []const u8,
) void {
    const per_metre: f64 = @floatFromInt(core.fighting.frame_data.units_per_metre);
    lua.createTable(0, 12);
    _ = lua.pushString(@tagName(event.kind));
    lua.setField(-2, "kind");
    if (self.world.isAlive(attacker)) pushEntityHandle(self, lua, attacker) else lua.pushNil();
    lua.setField(-2, "attacker");
    if (self.world.isAlive(defender)) pushEntityHandle(self, lua, defender) else lua.pushNil();
    lua.setField(-2, "defender");
    if (self.world.isAlive(stage)) pushEntityHandle(self, lua, stage) else lua.pushNil();
    lua.setField(-2, "stage");
    // Compatibility fields matching `game_events` shape.
    if (self.world.isAlive(attacker)) pushEntityHandle(self, lua, attacker) else lua.pushNil();
    lua.setField(-2, "source");
    if (self.world.isAlive(defender)) pushEntityHandle(self, lua, defender) else lua.pushNil();
    lua.setField(-2, "other");
    lua.pushNumber(@floatFromInt(event.damage));
    lua.setField(-2, "value");
    _ = lua.pushString(move_name);
    lua.setField(-2, "move");
    lua.pushInteger(event.damage);
    lua.setField(-2, "damage");
    lua.pushInteger(event.hitstop);
    lua.setField(-2, "hitstop");
    lua.pushBoolean(event.counter_hit);
    lua.setField(-2, "counter_hit");
    lua.pushNumber(@as(f64, @floatFromInt(event.x)) / per_metre);
    lua.setField(-2, "x");
    lua.pushNumber(@as(f64, @floatFromInt(event.y)) / per_metre);
    lua.setField(-2, "y");
}

fn findStageForFighter(world: *const core.ecs.World, fighter_entity: Entity) ?Entity {
    const FightStage = core.components.FightStage;
    for (world.entitiesWith(FightStage)) |stage_entity| {
        const stage = world.getComponent(stage_entity, FightStage) orelse continue;
        if (stage.fighter_a == fighter_entity or stage.fighter_b == fighter_entity) return stage_entity;
    }
    return null;
}

fn resolveEntityArg(lua: *Lua, index: i32) ?Entity {
    if (lua.isNoneOrNil(index)) return null;
    return entityArg(lua, index);
}

fn tableBool(lua: *Lua, table: i32, key: [:0]const u8) ?bool {
    defer lua.pop(1);
    if (lua.getField(table, key) != .boolean) return null;
    return lua.toBoolean(-1);
}

/// `zigame.fight.state(entity)` -> detailed fighter + round state table, or nil.
fn luaFightState(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.pushNil();
        return 1;
    };
    const fighter = self.world.getComponent(entity, core.components.Fighter) orelse {
        lua.pushNil();
        return 1;
    };
    const state = fighter.state;
    const per_metre: f64 = @floatFromInt(core.fighting.frame_data.units_per_metre);
    const moveset = if (self.fight_library) |lib| lib.get(fighter.movesetPath()) else null;
    const move_source: []const u8 = if (moveset) |set|
        (if (state.move != core.fighting.match.no_move and state.move < set.moves.len) set.moves[state.move].name else "")
    else
        "";
    // Everything read before the first allocation, which may run a
    // finalizer that touches the fighters or loads a moveset.
    var move_buffer: [64]u8 = undefined;
    const move_len = @min(move_source.len, move_buffer.len);
    @memcpy(move_buffer[0..move_len], move_source[0..move_len]);
    const move_name = move_buffer[0..move_len];
    const max_health = if (moveset) |set| set.health else state.health;
    const max_meter = if (moveset) |set| set.meter_max else 0;

    lua.createTable(0, 22);
    lua.pushInteger(state.health);
    lua.setField(-2, "health");
    lua.pushInteger(max_health);
    lua.setField(-2, "max_health");
    lua.pushInteger(state.meter);
    lua.setField(-2, "meter");
    lua.pushInteger(max_meter);
    lua.setField(-2, "max_meter");
    _ = lua.pushString(@tagName(state.action));
    lua.setField(-2, "state");
    _ = lua.pushString(move_name);
    lua.setField(-2, "move");
    lua.pushInteger(state.frame);
    lua.setField(-2, "frame");
    lua.pushInteger(if (state.facing == .right) 1 else -1);
    lua.setField(-2, "facing");
    lua.pushInteger(if (state.action == .hitstun) state.stun else 0);
    lua.setField(-2, "hitstun");
    lua.pushInteger(if (state.action == .blockstun) state.stun else 0);
    lua.setField(-2, "blockstun");
    lua.pushInteger(state.stun);
    lua.setField(-2, "stun");
    lua.pushInteger(state.combo);
    lua.setField(-2, "combo");
    lua.pushBoolean(!state.airborne());
    lua.setField(-2, "grounded");
    lua.pushInteger(state.throw_invuln);
    lua.setField(-2, "throw_invuln");
    lua.pushNumber(@as(f64, @floatFromInt(state.x)) / per_metre);
    lua.setField(-2, "x");
    lua.pushNumber(@as(f64, @floatFromInt(state.y)) / per_metre);
    lua.setField(-2, "y");
    lua.pushNumber(@as(f64, @floatFromInt(state.vx)) / per_metre);
    lua.setField(-2, "vx");
    lua.pushNumber(@as(f64, @floatFromInt(state.vy)) / per_metre);
    lua.setField(-2, "vy");
    if (findStageForFighter(self.world, entity)) |stage_entity| {
        if (self.world.getComponent(stage_entity, core.components.FightStage)) |stage_ptr| {
            const stage = stage_ptr.*;
            const rounds = if (stage.fighter_a == entity) stage.wins_a else stage.wins_b;
            lua.pushInteger(rounds);
            lua.setField(-2, "rounds");
            lua.pushInteger(stage.round);
            lua.setField(-2, "round");
            _ = lua.pushString(@tagName(stage.phase));
            lua.setField(-2, "round_state");
            lua.pushBoolean(stage.phase == .match_over);
            lua.setField(-2, "match_over");
            lua.pushInteger(stage.time_left);
            lua.setField(-2, "time_left");
        }
    }
    return 1;
}

/// `zigame.fight.stage(stage_entity)` -> stage status table, or nil.
fn luaFightStage(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.pushNil();
        return 1;
    };
    // By value: `createTable` may run a finalizer that grows the store.
    const stage = (self.world.getComponent(entity, core.components.FightStage) orelse {
        lua.pushNil();
        return 1;
    }).*;
    lua.createTable(0, 12);
    _ = lua.pushString(@tagName(stage.phase));
    lua.setField(-2, "phase");
    lua.pushInteger(stage.round);
    lua.setField(-2, "round");
    lua.pushInteger(stage.wins_a);
    lua.setField(-2, "wins_a");
    lua.pushInteger(stage.wins_b);
    lua.setField(-2, "wins_b");
    lua.pushInteger(stage.time_left);
    lua.setField(-2, "time_left");
    lua.pushInteger(stage.hitstop);
    lua.setField(-2, "hitstop");
    lua.pushInteger(stage.shake);
    lua.setField(-2, "shake");
    lua.pushBoolean(stage.phase == .match_over);
    lua.setField(-2, "match_over");
    lua.pushBoolean(stage.training);
    lua.setField(-2, "training");
    lua.pushInteger(stage.advantage);
    lua.setField(-2, "advantage");
    if (self.world.isAlive(stage.fighter_a)) pushEntityHandle(self, lua, stage.fighter_a) else lua.pushNil();
    lua.setField(-2, "fighter_a");
    if (self.world.isAlive(stage.fighter_b)) pushEntityHandle(self, lua, stage.fighter_b) else lua.pushNil();
    lua.setField(-2, "fighter_b");
    return 1;
}

/// `zigame.fight.projectiles(stage_entity)` -> list of active projectiles in world metres.
fn luaFightProjectiles(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.createTable(0, 0);
        return 1;
    };
    // By value: every row below allocates, and may run a finalizer.
    const stage = (self.world.getComponent(entity, core.components.FightStage) orelse {
        lua.createTable(0, 0);
        return 1;
    }).*;
    const origin = if (self.world.getComponent(entity, core.components.Transform)) |tr| tr.position else core.math.vec3_zero;
    const per_metre: f64 = @floatFromInt(core.fighting.frame_data.units_per_metre);
    lua.createTable(0, 0);
    var out_index: i64 = 1;
    for (stage.projectiles) |proj| {
        if (!proj.active) continue;
        lua.createTable(0, 10);
        const owner_entity = if (proj.owner == 0) stage.fighter_a else stage.fighter_b;
        if (self.world.isAlive(owner_entity)) pushEntityHandle(self, lua, owner_entity) else lua.pushNil();
        lua.setField(-2, "owner");
        lua.pushInteger(@as(i64, proj.owner) + 1); // `owner` is a u1: side 2 overflows it
        lua.setField(-2, "side");
        lua.pushNumber(@as(f64, origin[0]) + @as(f64, @floatFromInt(proj.x)) / per_metre);
        lua.setField(-2, "x");
        lua.pushNumber(@as(f64, origin[1]) + @as(f64, @floatFromInt(proj.y)) / per_metre);
        lua.setField(-2, "y");
        lua.pushNumber(@as(f64, @floatFromInt(proj.vx)) / per_metre);
        lua.setField(-2, "vx");
        lua.pushNumber(@as(f64, @floatFromInt(proj.vy)) / per_metre);
        lua.setField(-2, "vy");
        lua.pushNumber(@as(f64, @floatFromInt(proj.width)) / per_metre);
        lua.setField(-2, "width");
        lua.pushNumber(@as(f64, @floatFromInt(proj.height)) / per_metre);
        lua.setField(-2, "height");
        lua.pushInteger(proj.remaining);
        lua.setField(-2, "remaining");
        lua.pushInteger(proj.hits_left);
        lua.setField(-2, "hits_left");
        lua.setIndexRaw(-2, out_index);
        out_index += 1;
    }
    return 1;
}

/// `zigame.fight.set_input(entity, { dir = 1..9, left, right, up, down, buttons = {"L","M"} | bitmask })` -> bool.
/// Drives a fighter deterministically for the next tick (CPU AI opponents, scripted demos).
fn luaFightSetInput(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.fight.set_input");
    const self = ScriptRuntime.fromState(lua);
    const Fighter = core.components.Fighter;
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    if (self.world.getComponent(entity, Fighter) == null) {
        lua.pushBoolean(false);
        return 1;
    }
    if (lua.isNoneOrNil(2) or lua.typeOf(2) != .table) {
        const fighter = self.world.getComponentMut(entity, Fighter) orelse {
            lua.pushBoolean(false);
            return 1;
        };
        fighter.override_active = false;
        lua.pushBoolean(true);
        return 1;
    }
    const abs = lua.absIndex(2);
    // Read every field that can run Lua (`getField` runs `__index`) before the
    // fighter is taken: an `__index` that adds Fighters grows the store and
    // moves it, and the write below landed in freed memory.
    const dir: ?i64 = if (tableNumber(lua, abs, "dir")) |dir_num| intPart(dir_num) else null;
    const left = tableBool(lua, abs, "left");
    const right = tableBool(lua, abs, "right");
    const up_override = tableBool(lua, abs, "up");
    const down_override = tableBool(lua, abs, "down");
    const btn_type = lua.getField(abs, "buttons");
    // The buttons value stays on the stack until the answer is pushed; from
    // here on the table is read raw.
    const fighter = self.world.getComponentMut(entity, Fighter) orelse {
        lua.pop(1);
        lua.pushBoolean(false);
        return 1;
    };
    var input = core.fighting.match.Input{};
    if (dir) |d| {
        if (d >= 1 and d <= 9) {
            const forward = (d == 3 or d == 6 or d == 9);
            const back = (d == 1 or d == 4 or d == 7);
            const up = (d == 7 or d == 8 or d == 9);
            const down = (d == 1 or d == 2 or d == 3);
            input.stick.up = up;
            input.stick.down = down;
            if (fighter.state.facing == .right) {
                input.stick.right = forward;
                input.stick.left = back;
            } else {
                input.stick.left = forward;
                input.stick.right = back;
            }
        }
    }
    if (left) |v| input.stick.left = v;
    if (right) |v| input.stick.right = v;
    if (up_override) |v| input.stick.up = v;
    if (down_override) |v| input.stick.down = v;

    const moveset = if (self.fight_library) |lib| lib.get(fighter.movesetPath()) else null;
    if (btn_type == .number) {
        // A NaN, infinite or huge mask is no buttons, not a crash.
        if (intAt(lua, -1)) |raw| input.buttons = @truncate(@as(u64, @bitCast(raw)));
    } else if (btn_type == .table) {
        const tbl = lua.absIndex(-1);
        var idx: i64 = 1;
        while (true) : (idx += 1) {
            const elem_type = lua.getIndexRaw(tbl, idx);
            defer lua.pop(1);
            if (elem_type == .nil) break;
            if (elem_type == .string) {
                const name = lua.toString(-1) catch continue;
                if (moveset) |set| {
                    if (name.len == 1) {
                        if (set.buttonBit(name[0])) |bit| {
                            input.buttons |= bit;
                            continue;
                        }
                    }
                    var scratch: [1]u8 = undefined;
                    for (0..set.buttons.len) |bidx| {
                        if (std.mem.eql(u8, set.actionFor(bidx, &scratch), name)) {
                            input.buttons |= @as(core.fighting.motion.Buttons, 1) << @intCast(bidx);
                            break;
                        }
                    }
                }
            } else if (elem_type == .number) {
                const bit_index = intAt(lua, -1) orelse continue;
                if (bit_index >= 1 and bit_index <= 8) {
                    input.buttons |= @as(core.fighting.motion.Buttons, 1) << @intCast(bit_index - 1);
                }
            }
        }
    }
    fighter.override_active = true;
    fighter.override_input = input;
    // Pop the buttons value before the answer: popping it after (a `defer`)
    // answered the buttons field instead of `true`.
    lua.pop(1);
    lua.pushBoolean(true);
    return 1;
}

/// `zigame.fight.rematch(stage_entity)` -> bool. Resets rounds, wins, meter, and projectiles.
fn luaFightRematch(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.fight.rematch");
    const self = ScriptRuntime.fromState(lua);
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(core.fighting.system.rematch(self.world, entity));
    return 1;
}

// ─── zigame.camera.* (docs/RENDERING.md) ───────────────────────────────────

fn viewportSizeOf(self: *ScriptRuntime) [2]u32 {
    if (self.viewport_hook) |hook| return hook.size(hook.ctx);
    return .{ 1280, 720 };
}

/// `zigame.camera.viewport_size()` -> `{ width, height }`.
fn luaCameraViewportSize(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const size = viewportSizeOf(self);
    lua.createTable(0, 2);
    lua.pushInteger(size[0]);
    lua.setField(-2, "width");
    lua.pushInteger(size[1]);
    lua.setField(-2, "height");
    return 1;
}

/// `zigame.camera.world_to_screen(pos)` -> `{ x, y, on_screen, distance }` or nil.
fn luaCameraWorldToScreen(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const point = vec3Arg(lua, 1);
    const size = viewportSizeOf(self);
    const placed = core.ui.world_label.projectPoint(self.world, point, size[0], size[1]) orelse {
        lua.pushNil();
        return 1;
    };
    lua.createTable(0, 4);
    lua.pushNumber(placed.x);
    lua.setField(-2, "x");
    lua.pushNumber(placed.y);
    lua.setField(-2, "y");
    lua.pushBoolean(placed.on_screen);
    lua.setField(-2, "on_screen");
    lua.pushNumber(placed.distance);
    lua.setField(-2, "distance");
    return 1;
}

/// `zigame.camera.screen_to_ray(x, y)` -> `{ origin = {x,y,z}, direction = {x,y,z} }` or nil.
fn luaCameraScreenToRay(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const x: f32 = @floatCast(lua.checkNumber(1));
    const y: f32 = @floatCast(lua.checkNumber(2));
    const size = viewportSizeOf(self);
    const camera = core.ui.world_label.activeCamera(self.world) orelse {
        lua.pushNil();
        return 1;
    };
    const ray = core.ui.world_label.screenToRay(camera, x, y, size[0], size[1]) orelse {
        lua.pushNil();
        return 1;
    };
    lua.createTable(0, 2);
    pushVec3(lua, ray.origin);
    lua.setField(-2, "origin");
    pushVec3(lua, ray.direction);
    lua.setField(-2, "direction");
    return 1;
}

/// `zigame.camera.shake(intensity [, duration [, entity]])` — trigger trauma shake.
fn luaCameraShake(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.camera.shake");
    const self = ScriptRuntime.fromState(lua);
    const intensity: f32 = @floatCast(lua.checkNumber(1));
    const duration: f32 = if (lua.isNoneOrNil(2)) 0.25 else @floatCast(lua.checkNumber(2));
    const target: ?Entity = if (!lua.isNoneOrNil(3)) resolveEntityArg(lua, 3) else blk: {
        var best: ?Entity = null;
        var best_priority: i32 = std.math.minInt(i32);
        for (self.world.entitiesWith(core.components.CameraComponent)) |entity| {
            const cam = self.world.getComponent(entity, core.components.CameraComponent) orelse continue;
            if (!cam.active) continue;
            if (best == null or cam.priority > best_priority or (cam.priority == best_priority and entity < best.?)) {
                best = entity;
                best_priority = cam.priority;
            }
        }
        break :blk best;
    };
    const entity = target orelse return 0;
    if (self.world.getComponentMut(entity, core.components.CameraComponent)) |cam| {
        cam.triggerShake(intensity, duration);
    }
    return 0;
}

// ─── zigame.animation.* (docs/RENDERING.md) ────────────────────────────────

pub fn animationModelOf(self: *ScriptRuntime, entity: Entity) ?*const core.animation.library.Entry {
    const lib = self.animation_library orelse return null;
    const mesh = self.world.getComponent(entity, core.components.MeshRenderer) orelse return null;
    if (!core.assets.asset_path.isAssetRef(mesh.getMesh())) return null;
    return lib.get(mesh.getMesh());
}

/// `zigame.animation.duration(entity [, clip_name])` -> clip length in seconds, or nil.
fn luaAnimationDuration(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.pushNil();
        return 1;
    };
    const entry = animationModelOf(self, entity) orelse {
        lua.pushNil();
        return 1;
    };
    const clip_name: []const u8 = if (!lua.isNoneOrNil(2))
        lua.checkString(2)
    else if (self.world.getComponent(entity, core.components.Animator)) |anim|
        anim.getClip()
    else
        "";
    const clip = entry.model.findAnimation(clip_name) orelse {
        lua.pushNil();
        return 1;
    };
    lua.pushNumber(clip.duration);
    return 1;
}

/// `zigame.animation.clips(entity)` -> array of clip names.
fn luaAnimationClips(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.createTable(0, 0);
        return 1;
    };
    const entry = animationModelOf(self, entity) orelse {
        lua.createTable(0, 0);
        return 1;
    };
    lua.createTable(@intCast(entry.model.animations.len), 0);
    for (entry.model.animations, 1..) |clip, idx| {
        _ = lua.pushString(clip.name);
        lua.setIndexRaw(-2, @intCast(idx));
    }
    return 1;
}

/// `zigame.animation.bones(entity)` -> array of the names of its model's bones, in the file's order:
/// what `bone_transform`, a `BoneAttachment` and a layer's `bones` are written with.
fn luaAnimationBones(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    lua.createTable(0, 0);
    const entity = resolveEntityArg(lua, 1) orelse return 1;
    const entry = animationModelOf(self, entity) orelse return 1;
    const model = &entry.model;
    var count: i64 = 0;
    for (model.nodes, 0..) |node, index| {
        if (node.name.len == 0 or !isJoint(model, @intCast(index))) continue;
        count += 1;
        _ = lua.pushString(node.name);
        lua.setIndexRaw(-2, count);
    }
    return 1;
}

/// Whether a skin hangs on the node; in a file with no skin, every node is a bone.
fn isJoint(model: *const core.assets.gltf.Model, node: u32) bool {
    if (model.skins.len == 0) return true;
    for (model.skins) |*skin| {
        if (std.mem.indexOfScalar(u32, skin.joints, node) != null) return true;
    }
    return false;
}

/// `zigame.animation.is_finished(entity [, layer])` -> true when a non-looping clip reached its end:
/// the `Animator`'s, or a layer's.
fn luaAnimationIsFinished(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    if (!lua.isNoneOrNil(2)) {
        const stack = self.world.getComponent(entity, core.components.AnimationLayers);
        const index = if (stack) |layers| layerIndex(lua, 2, layers) else null;
        lua.pushBoolean(if (index) |row| stack.?.layers[row].finished else false);
        return 1;
    }
    const anim = self.world.getComponent(entity, core.components.Animator) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    if (anim.loop) {
        lua.pushBoolean(false);
        return 1;
    }
    const entry = animationModelOf(self, entity) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const clip = entry.model.findAnimation(anim.getClip()) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(clip.duration > 0 and anim.time >= clip.duration);
    return 1;
}

/// Which layer an argument means: its name, or its number counted from 1.
fn layerIndex(lua: *Lua, index: i32, stack: *const core.components.AnimationLayers) ?usize {
    if (lua.typeOf(index) == .number) {
        const number = lua.checkInteger(index);
        return if (number >= 1 and number <= stack.list().len) @intCast(number - 1) else null;
    }
    const name = lua.checkString(index);
    for (stack.list(), 0..) |*layer, row| {
        if (std.mem.eql(u8, layer.getName(), name)) return row;
    }
    return null;
}

/// `zigame.animation.layer(entity, layer)` -> a table of the layer's fields, or nil when the
/// entity has no such layer. `layer` is its name, or its number counted from 1.
fn luaAnimationLayer(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.pushNil();
        return 1;
    };
    const meta = &core.components.animation_layers_meta;
    const stack = self.world.getComponent(entity, core.components.AnimationLayers) orelse {
        lua.pushNil();
        return 1;
    };
    const index = layerIndex(lua, 2, stack) orelse {
        lua.pushNil();
        return 1;
    };
    const table = &meta.rows[0];
    const row = field_access.rowPtr(@ptrCast(stack), table, index);
    lua.createTable(0, @intCast(table.fields.len));
    for (table.fields) |*descriptor| {
        _ = lua.pushString(descriptor.name);
        pushFieldValue(self, lua, descriptor, row);
        lua.setTable(-3);
    }
    return 1;
}

/// `zigame.animation.set_layer(entity, layer, fields)`: change some fields of one layer, by the
/// component's own names (`weight`, `clip`, `speed`, …). A new `clip` fades in over the layer's
/// `fade` seconds. A layer, field, clip or bone that is not there is an error naming it: the arm
/// that stays still does not say why.
fn luaAnimationSetLayer(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    refuseReadOnly(lua, "zigame.animation.set_layer");
    const entity = entityArg(lua, 1);
    lua.checkType(3, .table);
    const meta = &core.components.animation_layers_meta;
    const table = &meta.rows[0];
    var staging: Staging = .{};
    {
        const stored = self.world.getComponent(entity, core.components.AnimationLayers) orelse
            raise(lua, "entity {d} has no AnimationLayers", .{entity});
        _ = staging.take(lua, meta, @ptrCast(stored));
    }
    const stack: *core.components.AnimationLayers = @ptrCast(@alignCast(&staging.bytes));
    const index = layerIndex(lua, 2, stack) orelse raiseLayers(lua, entity, stack);
    const layer = &stack.layers[index];
    const before = layer.*;
    var sets_clip = false;
    var sets_bones = false;
    var asks_once = false;
    var names_back = false;
    lua.pushNil();
    while (lua.next(3)) {
        if (lua.typeOf(-2) != .string) raise(lua, "set_layer: field names must be strings", .{});
        const key = lua.toString(-2) catch unreachable;
        const descriptor = for (table.fields) |*candidate| {
            if (std.mem.eql(u8, candidate.name, key)) break candidate;
        } else raise(lua, "a layer has no field \"{s}\"", .{key});
        applyField(lua, meta, descriptor, field_access.rowPtrMut(&staging.bytes, table, index), lua.getTop());
        if (std.mem.eql(u8, key, "clip")) sets_clip = true;
        if (std.mem.eql(u8, key, "bones")) sets_bones = true;
        if (std.mem.eql(u8, key, "once")) asks_once = layer.once;
        if (std.mem.eql(u8, key, "back_to")) names_back = true;
        lua.pop(1);
    }
    if (asks_once) {
        const written = layer.*;
        layer.askOnce(&before);
        if (names_back) {
            layer.back_to = written.back_to;
            layer.back_to_len = written.back_to_len;
            layer.back_time = written.back_time;
        }
    }
    if (animationModelOf(self, entity)) |entry| {
        const names = core.animation.layer_names;
        if (sets_clip and layer.clip_len > 0 and !names.plays(self.world, entity, &entry.model, layer.getClip())) {
            const near = names.nearestClip(&entry.model, layer.getClip()) orelse
                raise(lua, "no clip and no BlendTree called \"{s}\" (zigame.animation.clips lists them)", .{layer.getClip()});
            raise(lua, "no clip and no BlendTree called \"{s}\" (did you mean \"{s}\"?)", .{ layer.getClip(), near });
        }
        if (sets_bones) if (names.unknownBone(&entry.model, layer.getBones())) |bone| {
            const near = names.nearestBone(&entry.model, bone) orelse raise(lua, "no bone called \"{s}\"", .{bone});
            raise(lua, "no bone called \"{s}\" (did you mean \"{s}\"?)", .{ bone, near });
        };
    }
    commitComponent(self, lua, entity, meta, &staging.bytes);
    return 0;
}

/// No such layer: say which there are.
fn raiseLayers(lua: *Lua, entity: Entity, stack: *const core.components.AnimationLayers) noreturn {
    var buffer: [160]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    for (stack.list(), 1..) |*layer, number| {
        if (number > 1) writer.writeAll(", ") catch {};
        if (layer.name_len > 0) writer.writeAll(layer.getName()) catch {} else writer.print("{d}", .{number}) catch {};
    }
    raise(lua, "entity {d} has no such animation layer (it has: {s})", .{ entity, writer.buffered() });
}

/// The animation state machine `states` names, when the session can read it.
fn stateMachineOf(self: *ScriptRuntime, states: *const core.components.AnimationStates) ?*const core.animation.Machine {
    const lib = self.animation_library orelse return null;
    return core.animation.states.machineOf(lib, states);
}

/// No such parameter in the machine: say which it meant, or which there are.
fn raiseParameter(lua: *Lua, machine: *const core.animation.Machine, name: []const u8) noreturn {
    if (machine.nearestParameter(name)) |near| raise(lua, "the animation state machine has no parameter \"{s}\" (did you mean \"{s}\"?)", .{ name, near });
    var buffer: [200]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    for (machine.parameterList(), 0..) |*parameter, index| {
        if (index > 0) writer.writeAll(", ") catch {};
        writer.writeAll(parameter.getName()) catch {};
    }
    raise(lua, "the animation state machine has no parameter \"{s}\" (it has: {s})", .{ name, writer.buffered() });
}

/// Give `entity`'s machine parameter `name` the value `value` (a trigger:
/// non-zero fires it, zero drops it), checked against the machine.
fn setStateParameter(self: *ScriptRuntime, lua: *Lua, entity: Entity, name: []const u8, value: f32, fire: bool) void {
    const meta = &core.components.animation_states_meta;
    var staging: Staging = .{};
    {
        const stored = self.world.getComponent(entity, core.components.AnimationStates) orelse
            raise(lua, "entity {d} has no AnimationStates", .{entity});
        _ = staging.take(lua, meta, @ptrCast(stored));
    }
    const states: *core.components.AnimationStates = @ptrCast(@alignCast(&staging.bytes));
    var stored_value = value;
    var trigger = fire;
    if (stateMachineOf(self, states)) |machine| {
        const parameter = machine.findParameter(name) orelse raiseParameter(lua, machine, name);
        switch (parameter.kind) {
            .trigger => trigger = true,
            .int => stored_value = @round(value),
            .bool => stored_value = if (value != 0) 1 else 0,
            .float => {},
        }
        if (fire and parameter.kind != .trigger) raise(lua, "\"{s}\" is a {s}, not a trigger: give it a value with zigame.animation.set_param", .{ name, @tagName(parameter.kind) });
    }
    if (trigger and stored_value == 0) {
        states.dropParameter(name);
    } else if (!states.setParameter(name, if (trigger) 1 else stored_value)) {
        raise(lua, "entity {d} holds {d} animation parameters already", .{ entity, core.components.animation_states_mod.max_parameters });
    }
    commitComponent(self, lua, entity, meta, &staging.bytes);
}

/// `zigame.animation.set_param(entity, name, value)`: set a parameter of the entity's animation state
/// machine — a number, or true/false. A trigger is fired by true (`fire` says it shorter) and dropped by
/// false. A name the machine does not declare is an error naming the nearest one.
fn luaAnimationSetParam(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    refuseReadOnly(lua, "zigame.animation.set_param");
    const entity = entityArg(lua, 1);
    const name = lua.checkString(2);
    const value: f32 = switch (lua.typeOf(3)) {
        .boolean => if (lua.toBoolean(3)) 1 else 0,
        .number => @floatCast(lua.checkNumber(3)),
        else => raise(lua, "set_param: the value of \"{s}\" is a number or true/false", .{name}),
    };
    setStateParameter(self, lua, entity, name, value, false);
    return 0;
}

/// `zigame.animation.fire(entity, trigger)`: fire a trigger of the entity's animation state machine. It
/// waits until a transition takes it.
fn luaAnimationFire(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    refuseReadOnly(lua, "zigame.animation.fire");
    const entity = entityArg(lua, 1);
    setStateParameter(self, lua, entity, lua.checkString(2), 1, true);
    return 0;
}

/// `zigame.animation.param(entity, name)` -> the parameter's value on this entity (its own, else the
/// machine's): a number, or true/false for a bool or a trigger. nil when the entity has no machine.
fn luaAnimationParam(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.pushNil();
        return 1;
    };
    const name = lua.checkString(2);
    const states = self.world.getComponent(entity, core.components.AnimationStates) orelse {
        lua.pushNil();
        return 1;
    };
    const machine = stateMachineOf(self, states) orelse {
        for (states.parameterList()) |*parameter| {
            if (std.mem.eql(u8, parameter.getName(), name)) {
                lua.pushNumber(parameter.value);
                return 1;
            }
        }
        lua.pushNil();
        return 1;
    };
    const declared = machine.findParameter(name) orelse raiseParameter(lua, machine, name);
    const value = core.animation.states.parameterValue(machine, states, name).?;
    switch (declared.kind) {
        .bool, .trigger => lua.pushBoolean(value != 0),
        .int, .float => lua.pushNumber(value),
    }
    return 1;
}

/// `zigame.animation.state(entity [, layer])` -> the state the layer's machine is in and the seconds in
/// it, or nil before its first step. `layer` is an `AnimationLayers` row's name; none is the Animator's.
fn luaAnimationState(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.pushNil();
        return 1;
    };
    const layer: []const u8 = if (lua.isNoneOrNil(2)) "" else lua.checkString(2);
    const states = self.world.getComponent(entity, core.components.AnimationStates) orelse {
        lua.pushNil();
        return 1;
    };
    if (stateMachineOf(self, states)) |machine| {
        if (!machine.hasLayer(layer)) {
            if (machine.nearestLayer(layer)) |near| raise(lua, "the animation state machine plays nothing on layer \"{s}\" (did you mean \"{s}\"?)", .{ layer, near });
            raise(lua, "the animation state machine plays nothing on layer \"{s}\"", .{layer});
        }
    }
    for (states.layerList()) |*row| {
        if (!std.mem.eql(u8, row.getLayer(), layer)) continue;
        // Copied out first: pushing a string may run a finaliser that moves the store.
        var name: [core.components.animation_states_mod.name_capacity]u8 = undefined;
        const length = row.state_len;
        @memcpy(name[0..length], row.getState());
        const time = row.time;
        _ = lua.pushString(name[0..length]);
        lua.pushNumber(time);
        return 2;
    }
    lua.pushNil();
    return 1;
}

/// `zigame.animation.bone_transform(entity, bone_name)` -> `{ position = {x,y,z}, rotation = {x,y,z,w} }` or nil.
fn luaAnimationBoneTransform(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.pushNil();
        return 1;
    };
    const bone_name = lua.checkString(2);
    const lib = self.animation_library orelse {
        lua.pushNil();
        return 1;
    };
    const pose = core.animation.boneWorldTransform(self.world, lib, entity, bone_name) orelse {
        lua.pushNil();
        return 1;
    };
    lua.createTable(0, 2);
    pushVec3(lua, pose.position);
    lua.setField(-2, "position");
    lua.createTable(4, 4);
    const quat_keys = [_][:0]const u8{ "x", "y", "z", "w" };
    inline for (0..4) |lane| {
        lua.pushNumber(pose.rotation[lane]);
        lua.setField(-2, quat_keys[lane]);
        lua.pushNumber(pose.rotation[lane]);
        lua.setIndexRaw(-2, @intCast(lane + 1));
    }
    lua.setField(-2, "rotation");
    return 1;
}

// ─── zigame.animation limbs (docs/RENDERING.md → "Limb IK") ───────────────

/// Which limb of `ik` an argument means: its name, its end bone's name, or its
/// number counted from 1.
fn limbIndex(lua: *Lua, index: i32, ik: *const core.components.LimbIk) ?usize {
    if (lua.typeOf(index) == .number) {
        const number = lua.checkInteger(index);
        return if (number >= 1 and number <= ik.list().len) @intCast(number - 1) else null;
    }
    const name = lua.checkString(index);
    for (ik.list(), 0..) |*limb, row| {
        if (std.mem.eql(u8, limb.getName(), name)) return row;
    }
    for (ik.list(), 0..) |*limb, row| {
        if (std.mem.eql(u8, limb.getBone(), name)) return row;
    }
    return null;
}

/// No such limb: say which there are.
fn raiseLimbs(lua: *Lua, entity: Entity, ik: *const core.components.LimbIk) noreturn {
    var buffer: [200]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    for (ik.list(), 1..) |*limb, number| {
        if (number > 1) writer.writeAll(", ") catch {};
        if (limb.name_len > 0) writer.writeAll(limb.getName()) catch {} else writer.print("{d}", .{number}) catch {};
    }
    raise(lua, "entity {d} has no such limb (it has: {s})", .{ entity, writer.buffered() });
}

/// A copy of the entity's `LimbIk` in `staging`, to change and commit.
fn stagedLimbIk(self: *ScriptRuntime, lua: *Lua, entity: Entity, staging: *Staging) *core.components.LimbIk {
    const stored = self.world.getComponent(entity, core.components.LimbIk) orelse
        raise(lua, "entity {d} has no LimbIk", .{entity});
    _ = staging.take(lua, &core.components.limb_ik_meta, @ptrCast(stored));
    return @ptrCast(@alignCast(&staging.bytes));
}

/// A `{x, y, z}` table at `index`, or zero when it is absent.
fn optionalVec3(lua: *Lua, index: i32) core.math.Vec {
    if (lua.isNoneOrNil(index)) return .{ 0, 0, 0, 0 };
    if (lua.typeOf(index) != .table) raise(lua, "expected a vector table like {{x = 0, y = 1, z = 0}}", .{});
    return vec3Arg(lua, index);
}

/// The limb a call names, in `staging`'s copy.
fn stagedLimb(self: *ScriptRuntime, lua: *Lua, what: []const u8, staging: *Staging) struct { Entity, *core.components.LimbIkLimb } {
    refuseReadOnly(lua, what);
    const entity = entityArg(lua, 1);
    const ik = stagedLimbIk(self, lua, entity, staging);
    const index = limbIndex(lua, 2, ik) orelse raiseLimbs(lua, entity, ik);
    return .{ entity, &ik.limbs[index] };
}

/// `zigame.animation.reach(entity, limb, point [, normal])`: the limb goes to `point` in the
/// world, its palm or sole turned to `normal` when one is given; it plants where it arrives.
fn luaAnimationReach(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    var staging: Staging = .{};
    const entity, const limb = stagedLimb(self, lua, "zigame.animation.reach", &staging);
    if (lua.typeOf(3) != .table) raise(lua, "zigame.animation.reach: expected a point like {{x = 0, y = 1, z = 0}}", .{});
    limb.reachFor(vec3Arg(lua, 3), optionalVec3(lua, 4));
    commitComponent(self, lua, entity, &core.components.limb_ik_meta, &staging.bytes);
    return 0;
}

/// `zigame.animation.find(entity, limb, point [, direction])`: the limb finds the surface near
/// `point` (a ray along `direction` through it, or from the limb's first joint through it) and
/// goes there, turned to the surface, whatever its angle.
fn luaAnimationFind(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    var staging: Staging = .{};
    const entity, const limb = stagedLimb(self, lua, "zigame.animation.find", &staging);
    if (lua.typeOf(3) != .table) raise(lua, "zigame.animation.find: expected a point like {{x = 0, y = 1, z = 0}}", .{});
    limb.findNear(vec3Arg(lua, 3), optionalVec3(lua, 4));
    commitComponent(self, lua, entity, &core.components.limb_ik_meta, &staging.bytes);
    return 0;
}

/// `zigame.animation.plant(entity, limb [, point, normal])`: hold `point` (or where the limb
/// touches now) in the world, whatever the body does, until it steps or is released.
fn luaAnimationPlant(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    var staging: Staging = .{};
    const entity, const limb = stagedLimb(self, lua, "zigame.animation.plant", &staging);
    var point = limb.contact;
    var normal = limb.goal_normal;
    if (lua.isNoneOrNil(3)) {
        if (!limb.has_contact) raise(lua, "zigame.animation.plant: limb \"{s}\" touches nothing yet; give a point", .{limb.getName()});
    } else {
        if (lua.typeOf(3) != .table) raise(lua, "zigame.animation.plant: expected a point like {{x = 0, y = 1, z = 0}}", .{});
        point = vec3Arg(lua, 3);
        normal = optionalVec3(lua, 4);
    }
    // Held where it was put: the limb wants that point, so it does not step off it.
    limb.reachFor(point, normal);
    limb.plantAt(point, normal);
    commitComponent(self, lua, entity, &core.components.limb_ik_meta, &staging.bytes);
    return 0;
}

/// `zigame.animation.release(entity, limb)`: let go; the clip takes the limb back over its fade.
fn luaAnimationRelease(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    var staging: Staging = .{};
    const entity, const limb = stagedLimb(self, lua, "zigame.animation.release", &staging);
    limb.release();
    commitComponent(self, lua, entity, &core.components.limb_ik_meta, &staging.bytes);
    return 0;
}

/// `zigame.animation.set_limb(entity, limb, fields)`: change some fields of one limb, by the
/// component's own names (`weight`, `fade`, `fingers`, `pole`, …). A limb, field or bone that is
/// not there is an error naming it.
fn luaAnimationSetLimb(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    var staging: Staging = .{};
    const entity, const limb = stagedLimb(self, lua, "zigame.animation.set_limb", &staging);
    lua.checkType(3, .table);
    const meta = &core.components.limb_ik_meta;
    const table = &meta.rows[0];
    lua.pushNil();
    while (lua.next(3)) {
        if (lua.typeOf(-2) != .string) raise(lua, "set_limb: field names must be strings", .{});
        const key = lua.toString(-2) catch unreachable;
        const descriptor = for (table.fields) |*candidate| {
            if (std.mem.eql(u8, candidate.name, key)) break candidate;
        } else raise(lua, "a limb has no field \"{s}\"", .{key});
        applyField(lua, meta, descriptor, @ptrCast(limb), lua.getTop());
        lua.pop(1);
    }
    if (animationModelOf(self, entity)) |entry| {
        const names = core.animation.layer_names;
        var bones = core.components.limb_ik_mod.FingerNames.init(limb.getFingers());
        while (bones.next()) |bone| {
            if (core.animation.limb_ik.nodeNamed(&entry.model, bone) != null) continue;
            const near = names.nearestBone(&entry.model, bone) orelse raise(lua, "no bone called \"{s}\"", .{bone});
            raise(lua, "no bone called \"{s}\" (did you mean \"{s}\"?)", .{ bone, near });
        }
        if (core.animation.limb_ik.nodeNamed(&entry.model, limb.getBone()) == null) {
            const near = names.nearestBone(&entry.model, limb.getBone()) orelse raise(lua, "no bone called \"{s}\"", .{limb.getBone()});
            raise(lua, "no bone called \"{s}\" (did you mean \"{s}\"?)", .{ limb.getBone(), near });
        }
    }
    commitComponent(self, lua, entity, meta, &staging.bytes);
    return 0;
}

/// `zigame.animation.look_at(entity, target [, weight])`: the `LimbIk`'s look bones turn toward
/// `target`, an entity or a `{x, y, z}` point, by `weight` (1 when absent); nil stops looking.
fn luaAnimationLookAt(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    refuseReadOnly(lua, "zigame.animation.look_at");
    const entity = entityArg(lua, 1);
    var staging: Staging = .{};
    const ik = stagedLimbIk(self, lua, entity, &staging);
    const weight: f32 = if (lua.isNoneOrNil(3)) 1 else std.math.clamp(@as(f32, @floatCast(lua.checkNumber(3))), 0, 1);
    if (lua.isNoneOrNil(2)) {
        ik.look_weight = 0;
        ik.look_entity = null_entity;
    } else if (lua.typeOf(2) == .number or isEntityHandle(lua, 2)) {
        const looked = entityArg(lua, 2);
        if (!self.world.isAlive(looked)) raise(lua, "zigame.animation.look_at: entity {d} is not alive", .{looked});
        ik.look_entity = looked;
        ik.look_weight = weight;
    } else {
        if (lua.typeOf(2) != .table) raise(lua, "zigame.animation.look_at: expected an entity or a point like {{x = 0, y = 1, z = 0}}", .{});
        ik.lookAt(vec3Arg(lua, 2), weight);
    }
    if (ik.look_bones_len == 0) raise(lua, "zigame.animation.look_at: entity {d}'s LimbIk has no look_bones (\"Neck 30, Head 50\")", .{entity});
    commitComponent(self, lua, entity, &core.components.limb_ik_meta, &staging.bytes);
    return 0;
}

// ─── zigame.animation bones turned by hand (docs/RENDERING.md) ────────────

/// The model whose bones a call turns.
fn posedModel(self: *ScriptRuntime, lua: *Lua, entity: Entity, comptime what: []const u8) *const core.animation.library.Entry {
    return animationModelOf(self, entity) orelse raise(lua, what ++ ": entity {d} draws no model file with bones (call it on the entity with the MeshRenderer)", .{entity});
}

/// The name of one of its bones at `index`.
fn boneArg(lua: *Lua, index: i32, model: *const core.assets.gltf.Model, comptime what: []const u8) []const u8 {
    const bone = lua.checkString(index);
    if (core.animation.limb_ik.nodeNamed(model, bone) != null) return bone;
    const near = core.animation.layer_names.nearestBone(model, bone) orelse raise(lua, what ++ ": no bone called \"{s}\"", .{bone});
    raise(lua, what ++ ": no bone called \"{s}\" (did you mean \"{s}\"?)", .{ bone, near });
}

/// Seconds at `index`, 0 to 60, or null when there is none.
fn easeArg(lua: *Lua, index: i32, comptime what: []const u8) ?f32 {
    if (lua.isNoneOrNil(index)) return null;
    const seconds: f32 = @floatCast(lua.checkNumber(index));
    if (!(seconds >= 0 and seconds <= 60)) raise(lua, what ++ ": ease is seconds, 0 to 60", .{});
    return seconds;
}

/// `zigame.animation.turn_bone(entity, bone, turn [, {mode, move, weight, ease}])`: the bone
/// stands `turn` = {x, y, z} degrees about the model's own axes from rest, in the clip's place
/// ("over") or on top of it ("add"), over `ease` seconds. The same again changes nothing.
fn luaAnimationTurnBone(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    refuseReadOnly(lua, "zigame.animation.turn_bone");
    const entity = entityArg(lua, 1);
    const bone = boneArg(lua, 2, &posedModel(self, lua, entity, "zigame.animation.turn_bone").model, "zigame.animation.turn_bone");
    if (lua.typeOf(3) != .table) raise(lua, "zigame.animation.turn_bone: expected degrees like {{x = 0, y = 20, z = 0}}", .{});
    const turn = vec3Arg(lua, 3);
    var wanted = core.components.posed_bones_mod.Wanted{ .turn = .{ turn[0], turn[1], turn[2] } };
    var ease: f32 = 0;
    if (!lua.isNoneOrNil(4)) {
        lua.checkType(4, .table);
        lua.pushNil();
        while (lua.next(4)) {
            if (lua.typeOf(-2) != .string) raise(lua, "turn_bone: option names must be strings", .{});
            const key = lua.toString(-2) catch unreachable;
            const value = lua.getTop();
            if (std.mem.eql(u8, key, "mode")) {
                wanted.mode = std.meta.stringToEnum(core.components.BoneMode, lua.checkString(value)) orelse raise(lua, "turn_bone: mode is \"over\" (in the clip's place) or \"add\" (on top of it)", .{});
            } else if (std.mem.eql(u8, key, "move")) {
                if (lua.typeOf(value) != .table) raise(lua, "turn_bone: move is metres like {{x = 0, y = 0.1, z = 0}}", .{});
                const move = vec3Arg(lua, value);
                wanted.move = .{ move[0], move[1], move[2] };
            } else if (std.mem.eql(u8, key, "weight")) {
                wanted.weight = @floatCast(lua.checkNumber(value));
            } else if (std.mem.eql(u8, key, "ease")) {
                ease = easeArg(lua, value, "turn_bone").?;
            } else raise(lua, "turn_bone has mode, move, weight and ease, and no \"{s}\"", .{key});
            lua.pop(1);
        }
    }
    for (wanted.turn ++ wanted.move ++ [1]f32{wanted.weight}) |number| {
        if (!std.math.isFinite(number)) raise(lua, "turn_bone: every number must be finite", .{});
    }
    var posed = if (self.world.getComponent(entity, core.components.PosedBones)) |there| there.* else core.components.PosedBones{};
    posed.set(bone, wanted, ease) catch |err| raise(lua, "turn_bone: \"{s}\" of entity {d}: {s}", .{ bone, entity, core.components.posed_bones_mod.whyNot(err) });
    commitComponent(self, lua, entity, &core.components.posed_bones_meta, @ptrCast(&posed));
    return 0;
}

/// `zigame.animation.release_bone(entity [, bone [, ease]])` -> whether it was turned by hand:
/// the clips have the bone back over `ease` seconds; without a bone, every one of them.
fn luaAnimationReleaseBone(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    refuseReadOnly(lua, "zigame.animation.release_bone");
    const entity = entityArg(lua, 1);
    const ease = easeArg(lua, 3, "zigame.animation.release_bone") orelse 0;
    const bone: ?[]const u8 = if (lua.isNoneOrNil(2)) null else boneArg(lua, 2, &posedModel(self, lua, entity, "zigame.animation.release_bone").model, "zigame.animation.release_bone");
    const stored = self.world.getComponent(entity, core.components.PosedBones) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    var posed = stored.*;
    var turned = false;
    if (bone) |name| {
        while (posed.release(name, ease)) turned = true;
    } else {
        turned = posed.list().len > 0;
        posed.releaseAll(ease);
    }
    if (turned) commitComponent(self, lua, entity, &core.components.posed_bones_meta, @ptrCast(&posed));
    lua.pushBoolean(turned);
    return 1;
}

/// `zigame.animation.match_limb(entity, limb, "fk"|"ik" [, ease])`: a limb of its `LimbIk` goes on
/// by its bones turned by hand (`turn_bone`), or by its end held where it is (`reach`), from how
/// it is drawn, so the change isn't seen. `ease` is the limb's own `fade` when absent.
fn luaAnimationMatchLimb(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    refuseReadOnly(lua, "zigame.animation.match_limb");
    const entity = entityArg(lua, 1);
    const ik = self.world.getComponent(entity, core.components.LimbIk) orelse raise(lua, "entity {d} has no LimbIk", .{entity});
    const index = limbIndex(lua, 2, ik) orelse raiseLimbs(lua, entity, ik);
    const to = std.meta.stringToEnum(core.animation.limb_match.To, lua.checkString(3)) orelse
        raise(lua, "zigame.animation.match_limb: \"fk\" (its bones turned by hand) or \"ik\" (its end held where it is)", .{});
    const ease = easeArg(lua, 4, "zigame.animation.match_limb");
    const entry = posedModel(self, lua, entity, "zigame.animation.match_limb");
    const scratch = self.animation_library.?.frameAllocator();
    core.animation.limb_match.match(scratch, self.world, entity, entry, index, to, ease) catch |err| raise(lua, "zigame.animation.match_limb: {s}", .{switch (err) {
        error.NoLimb, error.NoBone => "the model has not the bones of that limb (zigame check says which)",
        error.SwitchedOff => "its LimbIk or its PosedBones is switched off, so what it holds isn't drawn",
        error.TooManyBones, error.NameTooLong => |why| core.components.posed_bones_mod.whyNot(why),
        error.OutOfMemory => "out of memory",
    }});
    return 0;
}

/// Whether the table at `index` is an entity handle (has an `id`).
fn isEntityHandle(lua: *Lua, index: i32) bool {
    const absolute = lua.absIndex(index);
    if (lua.typeOf(absolute) != .table) return false;
    _ = lua.pushString("id");
    const kind = lua.getTableRaw(absolute);
    lua.pop(1);
    return kind == .number;
}

/// `zigame.animation.limb(entity, limb)` -> a table of the limb's fields (`mode`, `target`,
/// `planted`, `goal`, …) and what the last tick measured: `reach` (the goal's distance over the
/// chain's length; over 1 is out of reach), `gap` (metres from the goal), `drift` (metres the
/// planted contact slid that tick), `palm` (degrees between the palm or sole and the surface, or
/// nil), `surface` (metres from the contact to the surface under it, or nil), `touching` (fingers
/// that touch), `contact`, `found`, `missing`, `stepping`; nil when there is no such limb.
fn luaAnimationLimb(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.pushNil();
        return 1;
    };
    const ik = self.world.getComponent(entity, core.components.LimbIk) orelse {
        lua.pushNil();
        return 1;
    };
    const index = limbIndex(lua, 2, ik) orelse {
        lua.pushNil();
        return 1;
    };
    const meta = &core.components.limb_ik_meta;
    const table = &meta.rows[0];
    const row = field_access.rowPtr(@ptrCast(ik), table, index);
    lua.createTable(0, @intCast(table.fields.len + 10));
    for (table.fields) |*descriptor| {
        _ = lua.pushString(descriptor.name);
        pushFieldValue(self, lua, descriptor, row);
        lua.setTable(-3);
    }
    const limb = &ik.limbs[index];
    lua.pushNumber(limb.reach_ratio);
    lua.setField(-2, "reach");
    lua.pushNumber(limb.gap);
    lua.setField(-2, "gap");
    lua.pushNumber(limb.drift);
    lua.setField(-2, "drift");
    if (limb.palm >= 0) lua.pushNumber(limb.palm) else lua.pushNil();
    lua.setField(-2, "palm");
    if (std.math.isNan(limb.surface)) lua.pushNil() else lua.pushNumber(limb.surface);
    lua.setField(-2, "surface");
    lua.pushInteger(limb.touching);
    lua.setField(-2, "touching");
    if (limb.has_contact) pushVec3(lua, limb.contact) else lua.pushNil();
    lua.setField(-2, "contact");
    lua.pushBoolean(limb.found);
    lua.setField(-2, "found");
    lua.pushBoolean(limb.missing);
    lua.setField(-2, "missing");
    lua.pushBoolean(limb.stepping());
    lua.setField(-2, "stepping");
    return 1;
}

// ─── zigame.tilemap.* (docs/RENDERING.md) ──────────────────────────────────

/// `zigame.tilemap.get(entity, col, row)` -> tile index integer (or nil if out of bounds / unloaded).
fn luaTilemapGet(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.pushNil();
        return 1;
    };
    const col_raw = lua.checkInteger(2);
    const row_raw = lua.checkInteger(3);
    if (col_raw < 0 or row_raw < 0) {
        lua.pushNil();
        return 1;
    }
    const col: u32 = std.math.cast(u32, col_raw) orelse {
        lua.pushNil();
        return 1;
    };
    const row: u32 = std.math.cast(u32, row_raw) orelse {
        lua.pushNil();
        return 1;
    };
    const map = self.world.getComponent(entity, core.components.Tilemap) orelse {
        lua.pushNil();
        return 1;
    };
    const patch = self.world.getComponent(entity, core.assets.tilemap.TilePatch);
    if (patch) |live| {
        if (live.get(col, row)) |overridden| {
            lua.pushInteger(overridden);
            return 1;
        }
    }
    const phys = self.physics orelse {
        lua.pushNil();
        return 1;
    };
    const grid = phys.tileGrid(map.getMap()) orelse {
        lua.pushNil();
        return 1;
    };
    if (col >= grid.width or row >= grid.height) {
        lua.pushNil();
        return 1;
    }
    lua.pushInteger(grid.at(col, row));
    return 1;
}

/// `zigame.tilemap.set(entity, col, row, tile_index)` -> bool.
fn luaTilemapSet(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.tilemap.set");
    const self = ScriptRuntime.fromState(lua);
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const col_raw = lua.checkInteger(2);
    const row_raw = lua.checkInteger(3);
    const tile_raw = lua.checkInteger(4);
    if (col_raw < 0 or row_raw < 0 or tile_raw < -1 or tile_raw > core.assets.tilemap.max_tile_index) {
        lua.pushBoolean(false);
        return 1;
    }
    const col: u32 = std.math.cast(u32, col_raw) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const row: u32 = std.math.cast(u32, row_raw) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const tile: i32 = @intCast(tile_raw);
    const map = self.world.getComponentMut(entity, core.components.Tilemap) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const TilePatch = core.assets.tilemap.TilePatch;
    const patch = self.world.getComponentMut(entity, TilePatch) orelse blk: {
        const store = self.world.ensureStore(core.ecs.typeId(TilePatch), @sizeOf(TilePatch), @alignOf(TilePatch)) catch {
            lua.pushBoolean(false);
            return 1;
        };
        const bytes = store.ensure(entity, null) catch {
            lua.pushBoolean(false);
            return 1;
        };
        const created: *TilePatch = @ptrCast(@alignCast(bytes));
        created.count = 0;
        break :blk created;
    };
    if (!patch.set(col, row, tile)) {
        lua.pushBoolean(false);
        return 1;
    }
    map.edit_revision +%= 1;
    lua.pushBoolean(true);
    return 1;
}

/// `zigame.tilemap.world_to_cell(entity, pos)` -> `{ col, row }` or nil.
fn luaTilemapWorldToCell(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.pushNil();
        return 1;
    };
    const map = self.world.getComponent(entity, core.components.Tilemap) orelse {
        lua.pushNil();
        return 1;
    };
    const cell_w = @max(map.cell_size[0], 0.0001);
    const cell_h = @max(map.cell_size[1], 0.0001);
    const world_pos = vec3Arg(lua, 2);
    const to_local = zm.inverse(core.world_matrices.worldOf(self.world, entity));
    const local = core.math.mul(core.math.vec4(world_pos[0], world_pos[1], world_pos[2], 1), to_local);
    // A point no cell an i64 can name (huge, infinite or NaN) is no cell:
    // nil, not a crash.
    const col = intPart(@floor(local[0] / cell_w)) orelse {
        lua.pushNil();
        return 1;
    };
    const row = intPart(@floor(-local[1] / cell_h)) orelse {
        lua.pushNil();
        return 1;
    };
    lua.createTable(0, 2);
    lua.pushInteger(col);
    lua.setField(-2, "col");
    lua.pushInteger(row);
    lua.setField(-2, "row");
    return 1;
}

/// `zigame.tilemap.cell_to_world(entity, col, row)` -> `{ x, y, z }` or nil.
fn luaTilemapCellToWorld(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = resolveEntityArg(lua, 1) orelse {
        lua.pushNil();
        return 1;
    };
    const map = self.world.getComponent(entity, core.components.Tilemap) orelse {
        lua.pushNil();
        return 1;
    };
    const col: f32 = @floatFromInt(lua.checkInteger(2));
    const row: f32 = @floatFromInt(lua.checkInteger(3));
    const cell_w = @max(map.cell_size[0], 0.0001);
    const cell_h = @max(map.cell_size[1], 0.0001);
    const local = core.math.vec4((col + 0.5) * cell_w, -(row + 0.5) * cell_h, 0, 1);
    const to_world = core.world_matrices.worldOf(self.world, entity);
    const world_pos = core.math.mul(local, to_world);
    pushVec3(lua, .{ world_pos[0], world_pos[1], world_pos[2], 0 });
    return 1;
}

// ─── zigame.nav.* ──────────────────────────────────────────────────────────

fn navTileLookup(ctx: *anyopaque, path: []const u8) ?*const core.assets.tilemap.TileGrid {
    const phys: *PhysicsWorld = @ptrCast(@alignCast(ctx));
    return phys.tileGrid(path);
}

/// `zigame.nav.find_path(from, to [, opts])` -> array of `{ x, y, z }` waypoints, or nil.
fn luaNavFindPath(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const from = vec3Arg(lua, 1);
    const to_idx: i32 = if (lua.typeOf(1) == .number) 4 else 2;
    const to = vec3Arg(lua, to_idx);
    const opts_idx: i32 = to_idx + (if (lua.typeOf(to_idx) == .number) @as(i32, 3) else @as(i32, 1));

    var opts = core.nav.Options{};
    if (self.physics) |phys| {
        opts.tiles = .{ .ctx = phys, .get = navTileLookup };
        if (phys.engine() == .two_d) opts.plane = .xy;
    }
    var ignore_buf: [16]Entity = undefined;
    var ignore_len: usize = 0;

    if (!lua.isNoneOrNil(opts_idx) and lua.typeOf(opts_idx) == .table) {
        const abs = lua.absIndex(opts_idx);
        if (tableNumber(lua, abs, "cell_size")) |v| opts.cell_size = @floatCast(v);
        if (tableNumber(lua, abs, "agent_radius")) |v| opts.agent_radius = @floatCast(v);
        if (tableNumber(lua, abs, "agent_height")) |v| opts.agent_height = @floatCast(v);
        if (tableNumber(lua, abs, "margin")) |v| opts.margin = @floatCast(v);
        if (tableNumber(lua, abs, "max_nodes")) |v| opts.max_nodes = @intFromFloat(std.math.clamp(v, 16, 32768));
        if (tableBool(lua, abs, "diagonal")) |v| opts.diagonal = v;
        if (tableBool(lua, abs, "simplify")) |v| opts.simplify = v;
        var plane_buf: [8]u8 = undefined;
        if (tableString(lua, abs, "plane", &plane_buf)) |p| {
            if (std.mem.eql(u8, p, "xy")) opts.plane = .xy else if (std.mem.eql(u8, p, "xz")) opts.plane = .xz;
        }
        if (lua.getField(abs, "bounds") == .table) {
            const b_abs = lua.absIndex(-1);
            var b: [4]f32 = .{ 0, 0, 0, 0 };
            var ok = true;
            for (0..4) |bi| {
                _ = lua.getIndexRaw(b_abs, @intCast(bi + 1));
                if (lua.typeOf(-1) == .number) {
                    b[bi] = @floatCast(lua.toNumber(-1) catch 0);
                } else ok = false;
                lua.pop(1);
            }
            if (ok) opts.bounds = b;
        }
        lua.pop(1);
        if (lua.getField(abs, "ignore") == .table) {
            const ig_abs = lua.absIndex(-1);
            var idx: i64 = 1;
            while (ignore_len < ignore_buf.len) : (idx += 1) {
                const elem = lua.getIndexRaw(ig_abs, idx);
                if (elem == .nil) {
                    lua.pop(1);
                    break;
                }
                if (elem == .number or elem == .table) {
                    ignore_buf[ignore_len] = entityArg(lua, -1);
                    ignore_len += 1;
                }
                lua.pop(1);
            }
        }
        lua.pop(1);
    }
    opts.ignore = ignore_buf[0..ignore_len];

    const path = core.nav.findPath(self.allocator, self.world, from, to, opts) catch raise(lua, "out of memory", .{});
    const waypoints = path orelse {
        lua.pushNil();
        return 1;
    };
    const handover = Handover.from(lua, &waypoints, pushWaypoints);
    self.allocator.free(waypoints);
    return handover.results(lua);
}

fn pushWaypoints(lua: *Lua, waypoints: *const []core.math.Vec) i32 {
    lua.createTable(@intCast(waypoints.len), 0);
    for (waypoints.*, 1..) |waypoint, idx| {
        pushVec3(lua, waypoint);
        lua.setIndexRaw(-2, @intCast(idx));
    }
    return 1;
}

// ─── zigame.cloth.* ────────────────────────────────────────────────────────

/// The Cloth component's `turbulence` range (components/cloth.zig).
const max_turbulence: f32 = 50;

/// `vec3Arg` for a cloth binding. Two rules for every one of them:
/// a NaN or an infinity (or a number past f32) is an
/// error — one NaN in the wind or an impulse fills every particle with NaN on
/// the next tick — and the arguments are all read before the garment is
/// taken, since reading a table runs its `__index`, which may remove the
/// Cloth and make the system free the instance.
pub fn finiteVec3Arg(lua: *Lua, index: i32, what: []const u8) core.math.Vec {
    const value = vec3Arg(lua, index);
    const lanes: [4]f32 = value;
    for (lanes[0..3]) |lane| {
        if (!std.math.isFinite(lane)) raise(lua, "{s}: a vector needs finite numbers", .{what});
    }
    return value;
}

/// The number at `index` (a numeric string too), `default` when there is
/// none; a NaN or infinite one is an error (`finiteVec3Arg`).
pub fn finiteNumberAt(lua: *Lua, index: i32, default: f32, what: []const u8) f32 {
    const value: f32 = @floatCast(lua.toNumber(index) catch return default);
    if (!std.math.isFinite(value)) raise(lua, "{s}: needs finite numbers", .{what});
    return value;
}

fn clothInstanceFor(self: *ScriptRuntime, entity: Entity) ?*core.cloth.Instance {
    const cloths = self.cloths orelse return null;
    if (!self.world.isAlive(entity)) return null;
    if (cloths.instanceOf(entity)) |inst| return inst;
    // Building the garment is a change: a read-only line (a watch, the
    // agent's `eval`) answers nil for one not built yet, as `crowdArg` does.
    if (self.read_only) return null;
    if (self.world.getComponent(entity, core.components.Cloth) == null) return null;
    cloths.sync(self.world, self.animation_library) catch return null;
    return cloths.instanceOf(entity);
}

/// The garment a rule asks about, or null: in a rollback match every machine
/// has its own, and none is told of (docs/NETWORKING.md -> "Rollback").
fn clothAskedAbout(self: *ScriptRuntime, entity: Entity, what: []const u8) ?*core.cloth.Instance {
    const cloths = self.cloths orelse return null;
    if (!cloths.answers(what)) return null;
    return clothInstanceFor(self, entity);
}

/// How many particles a push reached, as a rule is told it.
fn clothReached(self: *ScriptRuntime, affected: usize) i64 {
    return if (self.cloths.?.for_show) 0 else @intCast(affected);
}

/// `zigame.cloth.stats(entity)` -> table of live garment diagnostics, or nil.
fn luaClothStats(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const inst = clothAskedAbout(self, entity, "zigame.cloth.stats") orelse {
        lua.pushNil();
        return 1;
    };
    // Copied before `createTable`, which may run a finalizer that syncs the
    // cloth system and frees this instance.
    const st = inst.sim.stats;
    const ticks = inst.ticks;
    lua.createTable(0, 11);
    lua.pushInteger(@intCast(st.particles));
    lua.setField(-2, "particles");
    lua.pushInteger(@intCast(st.triangles));
    lua.setField(-2, "triangles");
    lua.pushInteger(@intCast(st.substeps));
    lua.setField(-2, "substeps");
    lua.pushInteger(@intCast(st.body_contacts));
    lua.setField(-2, "body_contacts");
    lua.pushInteger(@intCast(st.self_contacts));
    lua.setField(-2, "self_contacts");
    lua.pushInteger(@intCast(st.layer_contacts));
    lua.setField(-2, "layer_contacts");
    lua.pushNumber(@floatCast(st.max_body_penetration));
    lua.setField(-2, "max_body_penetration");
    lua.pushNumber(@floatCast(st.max_chord_penetration));
    lua.setField(-2, "max_chord_penetration");
    lua.pushNumber(@floatCast(st.max_self_penetration));
    lua.setField(-2, "max_self_penetration");
    lua.pushNumber(@floatCast(st.mean_fold_angle));
    lua.setField(-2, "mean_fold_angle");
    lua.pushNumber(st.last_tick_ms);
    lua.setField(-2, "last_tick_ms");
    lua.pushInteger(@intCast(ticks));
    lua.setField(-2, "ticks");
    return 1;
}

/// `zigame.cloth.set_wind(entity, {x, y, z} [, turbulence])` -> bool.
fn luaClothSetWind(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.cloth.set_wind");
    const self = ScriptRuntime.fromState(lua);
    const what = "zigame.cloth.set_wind";
    const entity = entityArg(lua, 1);
    const wind = finiteVec3Arg(lua, 2, what);
    const turb_idx: i32 = if (lua.typeOf(2) == .number) 5 else 3;
    // Clamped to the Cloth field's own range (components/cloth.zig).
    const turbulence: ?f32 = if (lua.typeOf(turb_idx) == .number)
        std.math.clamp(finiteNumberAt(lua, turb_idx, 0, what), 0, max_turbulence)
    else
        null;
    const comp = self.world.getComponentMut(entity, core.components.Cloth) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    comp.wind = .{ wind[0], wind[1], wind[2], 0 };
    if (turbulence) |value| comp.turbulence = value;
    const turbulence_now = comp.turbulence;
    if (clothInstanceFor(self, entity)) |inst| {
        inst.sim.settings.wind = .{ wind[0], wind[1], wind[2] };
        inst.sim.settings.turbulence = turbulence_now;
    }
    lua.pushBoolean(true);
    return 1;
}

/// `zigame.cloth.impulse(entity, center, radius, impulse)` -> affected particle count.
fn luaClothImpulse(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.cloth.impulse");
    const self = ScriptRuntime.fromState(lua);
    const what = "zigame.cloth.impulse";
    const entity = entityArg(lua, 1);
    // Every argument before the garment (see `finiteVec3Arg`).
    const center = finiteVec3Arg(lua, 2, what);
    const rad_idx: i32 = if (lua.typeOf(2) == .number) 5 else 3;
    const radius = finiteNumberAt(lua, rad_idx, 0, what);
    const imp = finiteVec3Arg(lua, rad_idx + 1, what);
    const inst = clothInstanceFor(self, entity) orelse {
        lua.pushInteger(0);
        return 1;
    };
    // In a tick that is run again the push has been given already.
    const affected = if (self.cloths.?.again) 0 else inst.sim.applyImpulse(.{ center[0], center[1], center[2] }, radius, .{ imp[0], imp[1], imp[2] });
    lua.pushInteger(clothReached(self, affected));
    return 1;
}

/// `zigame.cloth.grab(entity, pos, radius, target [, strength])` -> affected particle count.
fn luaClothGrab(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.cloth.grab");
    const self = ScriptRuntime.fromState(lua);
    const what = "zigame.cloth.grab";
    const entity = entityArg(lua, 1);
    const pos = finiteVec3Arg(lua, 2, what);
    const rad_idx: i32 = if (lua.typeOf(2) == .number) 5 else 3;
    const radius = finiteNumberAt(lua, rad_idx, 0, what);
    const tgt_idx: i32 = rad_idx + 1;
    const target = finiteVec3Arg(lua, tgt_idx, what);
    const str_idx: i32 = tgt_idx + (if (lua.typeOf(tgt_idx) == .number) @as(i32, 3) else @as(i32, 1));
    const strength = finiteNumberAt(lua, str_idx, 1, what);
    const inst = clothInstanceFor(self, entity) orelse {
        lua.pushInteger(0);
        return 1;
    };
    const affected = if (self.cloths.?.again) 0 else inst.sim.grab(.{ pos[0], pos[1], pos[2] }, radius, .{ target[0], target[1], target[2] }, strength);
    lua.pushInteger(clothReached(self, affected));
    return 1;
}

/// `zigame.cloth.pin(entity, particle_idx, {x, y, z})` -> bool.
fn luaClothPin(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.cloth.pin");
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    // A particle index is a u32; one past it (`1 << 32`) is no particle, not
    // an `@intCast` panic.
    const idx = std.math.cast(u32, lua.toInteger(2) catch -1) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const pos = finiteVec3Arg(lua, 3, "zigame.cloth.pin");
    const inst = clothInstanceFor(self, entity) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(inst.sim.setPin(idx, .{ pos[0], pos[1], pos[2] }));
    return 1;
}

/// `zigame.cloth.unpin(entity, particle_idx)` -> bool.
fn luaClothUnpin(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.cloth.unpin");
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const inst = clothInstanceFor(self, entity) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const idx = std.math.cast(u32, lua.toInteger(2) catch -1) orelse {
        lua.pushBoolean(false);
        return 1;
    };
    lua.pushBoolean(inst.sim.unpin(idx));
    return 1;
}

/// `zigame.cloth.reset(entity)` -> bool.
fn luaClothReset(lua: *Lua) i32 {
    refuseReadOnly(lua, "zigame.cloth.reset");
    const self = ScriptRuntime.fromState(lua);
    const cloths = self.cloths orelse {
        lua.pushBoolean(false);
        return 1;
    };
    const entity = entityArg(lua, 1);
    const had_one = cloths.resetEntity(self.world, entity);
    lua.pushBoolean(had_one or (cloths.for_show and self.world.getComponent(entity, core.components.Cloth) != null));
    return 1;
}

/// `zigame.cloth.particle(entity, index)` -> `{ x, y, z, vx, vy, vz, pinned }`, or nil.
fn luaClothParticle(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const entity = entityArg(lua, 1);
    const inst = clothAskedAbout(self, entity, "zigame.cloth.particle") orelse {
        lua.pushNil();
        return 1;
    };
    // `usize` is 32 bits on the web build: cast, never `@intCast`.
    const idx = std.math.cast(usize, lua.toInteger(2) catch -1) orelse {
        lua.pushNil();
        return 1;
    };
    if (idx >= inst.sim.positions.len) {
        lua.pushNil();
        return 1;
    }
    const pos = inst.sim.positions[idx];
    const vel = inst.sim.velocities[idx];
    const pinned = inst.sim.topology.inv_masses[idx] == 0.0;
    lua.createTable(0, 7);
    lua.pushNumber(@floatCast(pos[0]));
    lua.setField(-2, "x");
    lua.pushNumber(@floatCast(pos[1]));
    lua.setField(-2, "y");
    lua.pushNumber(@floatCast(pos[2]));
    lua.setField(-2, "z");
    lua.pushNumber(@floatCast(vel[0]));
    lua.setField(-2, "vx");
    lua.pushNumber(@floatCast(vel[1]));
    lua.setField(-2, "vy");
    lua.pushNumber(@floatCast(vel[2]));
    lua.setField(-2, "vz");
    lua.pushBoolean(pinned);
    lua.setField(-2, "pinned");
    return 1;
}
