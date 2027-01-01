# zigame — Architecture

How the engine and the editor are put together.

## Layout today

The tree as it stands. A change that adds a directory
or a top-level file keeps it current here. "Target layout (one binary)" below is the plan it
grew from.

```
```
src/
├── main.zig            the `zigame` binary: CLI (`cli/`), editor, MCP host
├── server_main.zig     the `zigame-server` binary (`zig build server`): `serve` and the other headless doors (`cli/server_commands.zig`),
│                       over the core modules only, so it holds no wgpu, SDL3, dvui or editor code (docs/NETWORKING.md -> "The container")
├── version.zig         the ENGINE's version, written once: `zigame --version`, the F1 sheet, MCP serverInfo, project.json's `engine`,
│                       the launch file's `engine`, the runtime pin's file name and the tag `v<version>`; build.zig holds build.zig.zon's copy equal
├── game.zig            `runEditor` (the frame loop over a project Session) + the Game interface runner
├── core.zig            module: ECS + math + components + serialization + schema + project (ZERO C deps)
├── scene_mod.zig       module: Camera, Light, Mesh (no C deps)
├── rendering.zig       module: GPU pipeline surface (wgpu)
├── platform_mod.zig    module: windowing (SDL3)
├── procgen_mod.zig     module: procedural generation
├── engine.zig          module: everything — what games import as "zigame"
├── core_web.zig        the browser-clean tier `web-check` compiles for wasm32-freestanding with zero imports (docs/WEB.md); core_wasi_tests.zig is `web-test`'s root
├── test_reachability_tests.zig   in `test:all` only: every `*_tests.zig` under src/ must be in the test binary (a file no test root names compiles nothing)
├── math/               vec.zig (`math.Vec`, `math.Mat`), transform.zig (`Transform`), euler.zig — zmath underneath
├── ecs/                world.zig (`World`), sparse_set.zig, erased_store.zig (`ErasedStore`), component_meta.zig + component_registry.zig (the Component
│                       Registry), field_access.zig, world_snapshot.zig, viewer.zig (how the person watching has it: shake, flash,
│                       text size; never saved or sent) — "The ECS and the Component Registry" below;
│                       world_journal.zig (what one action changed in a world, and how to put it back) over entity_ref.zig (an entity by its id and its birth)
├── components/         one file per built-in component (`fields` + `meta`, registered in `registerBuiltins()`); behaviours.zig, event_bus.zig and
│                       reactions.zig + reaction_columns.zig are the tick's behaviour phase ("The tick order" below)
├── scene/              serialization.zig (scene JSON from the registry), prefab.zig, scene_set.zig, smooth_motion.zig, hierarchy.zig,
│                       world_matrices.zig, entity_remap.zig; camera/ light/ mesh/
├── environment/        the `Environment`'s sky (docs/RENDERING.md -> "Environment"): sky.zig, ibl.zig (IBL maps built on the CPU), atmosphere.zig, presets.zig; weather.zig and wind.zig, the `Weather`'s rules, moved in the tick; plant_wind.zig, how far that wind leans what grows; daylight.zig, whether the sun is up: `dawn`, `dusk` and `NightLight`; clouds.zig, which clouds stand in the sky; downfall.zig, what falls out of it
├── shaders/            every WGSL shader the gpu/ passes build (pbr, shadow_pass, postprocess, post_effects, outline, custom_material, crowd_*, …)
├── procgen/planet.zig  the procedural worlds: graph.zig (a .gen.json of noise/combine/curve/warp/erosion/
│                       caves/biome nodes: reader with `check` diagnostics, evaluator — f32 + integer hashing only), field.zig (a Planet or a
│                       TerrainVolume as one density function with the edit log over it), edits.zig (the ordered dig/fill/smooth log and its JSON),
│                       chunk_mesher.zig (surface nets over a one-cell apron, positions from a global lattice, parts by biome), chunk_world.zig
│                       (octree LOD around the camera, nearest-first builds within a frame budget on N threads, stand-ins across a split/merge,
│                       edits that rebuild only what they reach, a digest over the wanted leaves), registry.zig (the Session's side table);
│                       gate27a_tests.zig is the gate. Part 2: floating_origin.zig (the FloatingOrigin re-centre + the 6,000 km jitter probe),
│                       wfc.zig + structures.zig (wave-function collapse over a .wfc.json tile set, integers only, a contradiction reported;
│                       ruins stood on the surface from the seed), scatter.zig (the graph's scatter rules per chunk), edit_sync.zig
│                       (host-authoritative edits over a NetSession: request, order, broadcast, a late joiner's seed + log),
│                       golden_tests.zig (Seedworld's planet as ONE pinned number, also run by `web-test`) and gate27_tests.zig.
│                       The older sdf/, generators/, chunk/, gpu/ trees stay parked
├── ops/                api.zig (the contract), ops.zig (`Session`: the type, its fields, open/deinit/pump and the vtable), mailbox.zig (thread hop), log_buffer.zig, and one
│                       <feature>_ops.zig per capability area beside them, each re-declared on `Session` under "Where the rest lives" — e.g.
│                       entity_ops, play_ops, tick_ops (the frame), input_ops, screen_ops, harness_ops, checkpoint_ops, history_ops, settings_ops,
│                       scene_ops.zig (several scenes: load modes, per-file saves, the
│                       scene-file ops), capture_ops.zig (the `capture`: a full-resolution still, or a replay as an image sequence +
│                       ffmpeg — docs/RENDERING.md -> "Capture"); gate<n>_tests.zig are the phase gates. api.zig is the contract (`Ops`);
│                       api/<area>.zig holds the request and result types by area (world, media, play, screens, systems, project, blender,
│                       publish, packages), re-exported; api/tool_table.zig defines `tools`, joining the nine api/tools_*.zig row runs in order
│                       (tool_table_tests.zig holds the order)
├── agent/              the coding-agent CLIs: api.zig (`AgentHost`, `api.Capabilities`), claude.zig, codex.zig, gemini.zig
│                       (adapters; Gemini's parts are gemini_acp.zig, gemini_policy.zig and gemini_bridge.zig; antigravity.zig and
│                       antigravity_acp.zig fill acp_cli.zig's table of what Google's two do their own way on that one host;
│                       project_file.zig tells both whether a file is the game's own),
│                       stream.zig, discover.zig, models.zig, turn_usage.zig, codex_hook.zig + codex_trust.zig,
│                       probe_main.zig (`zig build agent-probe`), fixtures/ (captured real turns)
├── history/            the history beyond undo (docs/HISTORY.md): history.zig, git.zig, change_summary.zig (core, pure), scene_diff.zig, slug.zig
├── cli/                args.zig (pure parser, help from `api.tools`), commands.zig (`run`/`execute`: dispatch), `<area>_commands.zig`
│                       (settings, game, play, test, build, scene, asset, history; ui_command.zig) hold the subcommands, command_session.zig opens a
│                       project (trust, error wording), launched_game.zig is the launcher rule
├── mcp/                Streamable HTTP MCP server; tools/resources generated from the contract. tools.zig is dispatch (`callTool`), approve and
│                       ask_person, the checkpoint reminder, grants and the tool gate; `<area>_tools.zig` (scene, playtest, game, system, settings,
│                       asset, history, build, package) are the handlers; tool_args.zig the argument reader and result writers
├── editor/             the shell. chat_pane.zig and preview_pane.zig keep each pane's type, fields, init/deinit and `draw`; their methods are the
│                       chat_*.zig files (fold, session_strip, history_*, transcript, setup, play_cards, followups, composer, commands, mentions) and
│                       preview_*.zig (input, gizmo, drop, sheets, commands, play, toolbar, status). inspect_drawer.zig holds the drawer's state and
│                       re-exports: pure parts in drawer_picking/fields/multi/rules/layout.zig, drawn parts in drawer_tree/panel/field_rows/
│                       reactions/import/widgets.zig. A test asks `ownsSourceFile` / `isOwnSource`, never a file name (docs/TESTING.md)
├── image/              dependency-free codecs: png.zig (encoder/decoder: screenshots, textures), jpeg.zig (decoder), picture.zig (either, by its bytes: what a texture goes through), hdr.zig
├── assets/             gltf.zig (glTF 2.0 / GLB loader, core), asset_path.zig, fixtures.zig; import.zig + import_settings.zig + material_file.zig + usage.zig (bringing outside files in — docs/ASSETS.md); import_kit.zig + zip_reader.zig + credits.zig (core: a kit — many files, a folder or a ZIP read safely from memory — in one call, and `credits.json`/`CREDITS.md`, where each asset came from and on what terms — docs/ASSETS.md -> "Importing a kit", "Credits and licences"); texture.zig + cache.zig (GPU, owned by the WorldRenderer); decode.zig + loader.zig + mip_chain.zig (core: loading OFF the frame — the preview and `zigame run` load in the background with placeholders, every readback/test/bench/replay/web build synchronously; docs/ASSETS.md -> "Loading in the background"); tilemap_chunks.zig (core: a map past 256x256 cells, up to 4096x4096, streams only the chunks the camera sees, pixel-equal to a whole build — docs/RENDERING.md -> "Streaming big tile maps")
├── gpu/                forward pipeline; world_renderer.zig (World → pipeline, shared by preview + screenshots: the state, `render` and the re-exports; its parts are world_camera, world_materials, world_visibility, world_lighting, world_terrain, world_instances, world_particles, world_sprites, world_skinning, world_shapes, world_kept, world_hiding and world_air); morph_pass.zig (the graphics card moves the vertices of a large face); headless.zig (no-surface device, readback); hud.zig + hud_dvui.zig (the Label overlay AND the screens, drawn by every host on one second encoder; docs/HUD.md, docs/UI.md); overlay_pipeline.zig (the editor's gizmo lines/triangles, drawn after post-processing, null for every non-editor host); surface_format.zig + surface_present.zig (the swapchain in a format the surface offers, and the present pass to any other — docs/RENDERING.md → "The swapchain"); culling.zig + occlusion.zig + transparency.zig (frustum culling, the `Occluder` buffer, emitters sorted among translucent meshes — pure, core tier); kept_draws.zig + kept_gather.zig + kept_growth.zig (what did not change since the last frame, on the CPU and on the GPU) and occluder_choice.zig + depth_pyramid.zig + kept_hide.zig (what hides what) — docs/RENDERING.md → "Kept draws", "What hides what"; decal_pipeline.zig + reflection_probes.zig (the `Decal` pass onto the opaque depth; `ReflectionProbe` captures, prefiltered on the GPU, bound as a group-0 variant) — docs/RENDERING.md → "Culling" … "Reflection probes"; Phase 22: the style buffer (`gpu_types.StyleParams`, group 0 binding 14) the toon and face-shaded surfaces read, `ForwardPipeline.renderOutlines` + shaders/outline.wgsl (inverted hulls), `buildCustomPipelines` + shaders/custom_material.wgsl (D38's WGSL materials, compiled under an error scope), post_effects' edge/paint/god-ray passes and the composite's LUT/pixelate/posterize/halftone/CRT/speed-line/impact stages — docs/RENDERING.md → "Toon shading" … "Capture"
├── project/            project.json manifest, loader, validation, embedded templates, the agent files (agent_files.zig: the guide as a stamped block + the merge that keeps a person's text; agent_recipes.zig: the recipe per feature, from the engine's own descriptions)
├── scripting/          Lua 5.4 runtime (one sandboxed state per World), registry-generated bindings, timers/events/input; docs/SCRIPTING.md
├── native/             a project's `src/` in Zig (docs/PROJECT_FORMAT.md -> "Native code"): sdk.zig (the project's API AND the
│                       C ABI, one file), compiler.zig (the pinned Zig, found and run; content-hash cache in .zigame/native/),
│                       module.zig (descriptors checked and copied), native.zig (`Native`: build, load, register, tick, swap),
│                       guard.c (the setjmp panic guard), library.zig (LoadLibraryW / std.DynLib); example/root.zig is `Wobble`,
│                       example/old_names/ a project with a `Team` of its own from before the engine had one
├── blender/            the art pipeline (docs/ASSETS.md -> "The art pipeline"; core tier, every Blender run behind a seam
│                       a test fakes): discover.zig (PATH, Program Files, Steam, zigame's tools folder, the version), install.zig (the pinned
│                       LTS from blender.org, SHA-256 against blender.org's own list, into the per-user tools folder, never PATH), addon.zig
│                       (zigame's add-on written into Blender's user scripts), scripts.zig + scripts/ (the embedded Python: the shared lib,
│                       the headless runner, the add-on with its loopback socket, the three checks, the pipeline stages), bridge.zig (a job
│                       folder run headless with --disable-autoexec, or in the connected window), report.zig (the JSON between the markers),
│                       art.zig (art/*.blend -> assets/ twins). The ops are ops/blender_ops.zig + art_ops.zig; the jobs side by side
│                       ops/blender_background.zig (blender_wait.zig: which call waits for which); the cards editor/blender_card.zig + blender_jobs_card.zig
├── physics/            PhysicsWorld over Jolt (vendor/zphysics) + the Box2D seam; RigidBody/Collider live in components/; docs/PHYSICS.md.
│                       Joint (jolt_joints/box2d_joints), Buoyancy (water.zig), Vehicle (jolt_vehicles/box2d_vehicles), going back a few
│                       ticks for a rollback match (world.zig `save`/`goBack`, jolt_hold.zig, util/state_block.zig),
│                       ragdoll.zig (a humanoid of jointed primitives), all in BOTH engines; body_fit.zig + skeleton_body.zig (a body
│                       from any skeleton, `<model>.body.json`), jolt_skeletons.zig + getting_up.zig (`Ragdoll`: a skinned character
│                       that falls and gets up, 3D), ragdoll_rocking.zig + jolt_rocking.zig (a push rocks a limb), jolt_loose.zig
│                       (a limb that hangs), jolt_standing.zig (it stands by its own strength); jolt_glue.zig declares zigame's own
│                       C glue (vendor/zphysics/libs/JoltC/JoltPhysicsC_Zigame.cpp) by hand, flat f32/u32 structs, size-checked at init.
│                       The kit (docs/PHYSICS.md -> "The physics kit"): state.zig (`PhysicsWorld.saveState`/`restoreState`,
│                       Jolt's recorder bit for bit, Box2D's bodies within tolerance), kit.zig (`Session.kit`: ropes before `sync`,
│                       impacts + destruction after the events), jolt_ragdolls.zig + active_ragdoll.zig + ragdoll_pose.zig
│                       (ActiveRagdoll, Grab: 3D only), destruction.zig, ropes.zig, impact_audio.zig; gate26a_tests.zig is the gate
├── animation/          skinned animation (core tier): pose.zig (TRS + blending), motion.zig (the recipe — weighted clip samples, also the renderer's pose-cache key), blend.zig (BlendTree), layers.zig (AnimationLayers: clips over the Animator's), states.zig (AnimationStates: the state machine a `.states.json` describes), root_motion.zig, foot_ik.zig, limb_ik.zig + limb_ik_tick.zig + look_at.zig (LimbIk: hands and feet to targets, planted; the head and eyes look), limb_chain.zig (chains longer than a limb, within their joints), pose_file.zig + kept_clips.zig (named poses beside a model, played as clips), bone_turns.zig (PosedBones: bones turned by hand), limb_match.zig (a limb from IK to them and back), morph.zig (the shapes a face wears), shown_shapes.zig (the ones for this machine's picture alone), library.zig (the tick's own glTF models, like physics' mesh cache); system.zig ticks through `Hooks` the Session passes (library, character mover, ground ray); docs/RENDERING.md → "Animation"
├── story/              scenes on a time line (core tier, docs/STORY.md): timeline_file.zig (the *.timeline.json format), timeline_plan.zig (inner time lines unrolled,
│                       keys grouped into tracks), timeline_eval.zig (what the plan is at a moment), timeline_runner.zig (one step of it in a World), camera_rig.zig +
│                       camera_path.zig + sway.zig (film cameras), film_stage.zig (who is in the picture, and the camera it is taken with) + film_lens.zig (what the
│                       renderer asks of such a camera), field_key.zig, clip_track.zig; ops/story_ops.zig is the session's end: input, sounds, screens, skipping;
│                       ops/film_ops.zig what a film has over the picture (bars, its colour, no HUD);
│                       talk_file.zig + talk_runner.zig (conversations; ops/talk_ops.zig), quest_file.zig + quest_runner.zig (quests; ops/quest_ops.zig), condition.zig +
│                       deed.zig (what they ask and do, in words); project/story_check.zig + story_names_check.zig are their `zigame check`
├── fighting/           the fighting kit: motion.zig (numpad input buffer, 236/623/[4]6/negative
│                       edge), frame_data.zig (the *.moves.json format: boxes, hit, cancels; 0.1 mm Units), match.zig (two fighters a frame at a time: a plain
│                       value, so a copy is a save), training.zig (measured frame data, the advantage readout, the dummy), system.zig (a FightStage's match
│                       in a World: Fighter + FightStage components, `fight` rows in the event trace); match_tests.zig pins a seeded match to ONE digest that
│                       `zig build web-test` reproduces in wasm32 — a rules change moves it (update it in the same commit); animation.zig (the clip + clip frame a
│                       fighter's model shows, from its state alone: the system writes every Animator on the fighter and its children with `playing` off —
│                       never give a fighter's Animator a clock or `step_fps`; the moves file's `animation`/`clip`/`step` say what plays). Afterimage's Rei and
│                       Kai are the art pipeline's: `src/templates/afterimage/art/` (fighter.py + <name>.json) rebuilds them, afterimage_tests.zig holds every
│                       clip the moves files name to the .glb (docs/ASSETS.md)
├── particles/          the CPU particle simulation (core tier): pool.zig (the hidden `Pool`), system.zig (`tickWith` + a raycast hook: collision, sub-emitters), ribbon.zig (ribbon/trail strips); `simulation: gpu` is gpu/gpu_particles.zig, outside the world; docs/RENDERING.md → "Particles"
├── effects/            an effect as one file (docs/EFFECTS.md; core tier): definition.zig + format.zig (every field with its limits, read and written),
│                       compile.zig (a file to numbers), instance.zig + system.zig (what plays: the Session's side table, `effects.play`), sim.zig (the
│                       particles' step on the processor, the same as the shader's), budget.zig (what a picture may take), words.zig (a sentence to a file),
│                       ready/ (the built-in effects) and sheets/ (the moving pictures, baked by gpu/effects_bake.zig). gpu/world_effects.zig draws all that
│                       plays, with one gpu/effects_*.zig for each kind of thing
├── crowd/              the crowd: units.zig (SoA rows, slot+generation ids, the cell-order reorder), flow_field.zig (the eikonal
│                       distance by fast marching over cost cells and a continuous direction per cell — never eight lanes; a blocked target cell is a source; rebuilt
│                       on change), footprint.zig (a collider's shape on the ground: obstacle cells, a target's AREA, an attackable's reach), spatial_hash.zig (the
│                       per-step counting sort), simulation.zig (one crowd: the four-phase tick on the job system, the attacks counted through the hash, digest,
│                       serialize/restore for the lockstep save), queries.zig (sphere/cone/box/ray/nearest, damage, kill), system.zig (`Crowds`: the Session's side
│                       table per `Crowd` entity — obstacles from static colliders and terrain, target areas by tag, attackables, the `CrowdWaves` spawn points ticked
│                       on the crowd's clock, the hidden `Handle` the renderer and the debug draw read), demo.zig (the 100,000-unit scene and the million), gate25a_tests.zig (part 1's
│                       gate), gate25c_tests.zig (two lockstep peers PLAY Swarmfall at 150 ms / 5 % loss, and net_simulate on it), golden_tests.zig
│                       (a Swarmfall-shaped run as ONE pinned digest that `zig build web-test` reproduces in wasm32 — a field, steering, spawn or attack change
│                       moves it: re-pin it in the same commit). The components
│                       are components/crowd.zig and crowd_waves.zig.
│                       Part 2, drawing (docs/SCALE.md -> "Drawing"): gpu/crowd_draw.zig (rows up once a frame, the cull pass, indirect draws, impostor atlases, baked
│                       models on the GPU) over shaders/crowd_*.wgsl; assets/vat.zig (a skinned glTF's clips baked to vertex animation, core tier);
│                       crowd/render_tests.zig + gpu/gate25b_tests.zig (the draw gate: 250,000 simulated + 1,000,000 drawn at 1080p)
├── nav/                agents that find their way (core tier, pure, browser-clean; docs/NAVIGATION.md): the ground in tiles, from solids to polygons —
│                       sources.zig (what is solid, and what changed) with height_ground.zig and voxel_ground.zig, shapes.zig + voxels.zig (solids cut into
│                       columns), open_field.zig (where a body fits), regions.zig, contours.zig, triangulate.zig + polygons.zig, heights.zig, narrows.zig (ways for
│                       one), leaps.zig (jumps, drops and ledges found by rule), builder.zig (one tile), tile.zig, mesh.zig (tiles joined), grounds.zig (a mesh a
│                       size of body, built on the job pool a few tiles a tick). Ways: search.zig (A*, the funnel), target.zig (where one ends), far.zig (the
│                       long look), areas.zig, link.zig, placed.zig (`NavLink`, doors), crossing.zig. Agents: system.zig (`Navigation`, the Session's),
│                       agents.zig + walker.zig (the phases of a tick), avoid.zig (reciprocal avoidance), others.zig, doorways.zig + manners.zig (a crowd at a
│                       door), sharing.zig (turns on a ladder), told.zig (what a save keeps of them). Asking: questions.zig, islands.zig, words.zig, map.zig + picture.zig. grid_nav.zig is `zigame.nav.find_path`'s flat grid, on its own
├── audio/              AudioEngine over miniaudio (vendor/miniaudio); AudioSource/AudioListener live in components/; host_mode.zig: a window host (`zigame run`, a packaged game, the editor, `zigame sound`) opens the sound device, everything headless and every test build none, ZIGAME_AUDIO=none mutes a run; nodes.zig: zigame's own miniaudio nodes (per-bus meters behind `get_buses`' rms/peak, the ReverbZone room, the AudioOcclusion low-pass fed by a physics ray the Session hands over as `AudioEngine.occluder`); docs/AUDIO.md
├── cues/               cue_file.zig (the `cues/<name>.cue.json` format: an effect, a sound and an animation under one name; docs/PROJECT_FORMAT.md -> "Cues").
│                       ops/cue_ops.zig plays one, net/cues.zig sends it
├── sound_design/       sounds and music the ENGINE makes (core tier, pure, browser-clean; docs/AUDIO.md -> "Making sounds and music"): synth.zig
│                       (oscillators, the SVF filter, the scale, SplitMix64, a polynomial sine and power of two — never libm, so a recipe is the
│                       same bytes everywhere), sfx.zig (sfxr-style sound effects: 18 presets, a seed, every parameter), music.zig (the composer:
│                       8 moods, key, tempo, bars; the loop rendered in its steady state, the intro its last bars faded in), recipe.zig (the
│                       <file>.recipe.json sidecar), wave_file.zig (16-bit WAVE), analysis.zig (peak, rms, length, pitch, onsets, chroma);
│                       golden_tests.zig pins every preset and a track of every mood to ONE digest `zig build web-test` reproduces in wasm32 —
│                       a synth, preset or mood change moves it: re-pin it in the same commit
├── debug_draw/         the debug draw (core tier): toggles.zig (the layers), pen.zig (camera + strokes),
│                       builder.zig (colliders/triggers/probes/frustum/ranges/waypoints/contacts, a crowd's flow field → overlay lines);
│                       drawn by the gizmo's overlay pass (`gpu/overlay_batch.zig` is its wgpu-free batch)
├── fuzz/               the fuzz harness over every reader of a stranger's file (core tier; docs/TESTING.md -> "Fuzzing"):
│                       fuzz.zig (corpus mode, the verdicts, the watchdog, the std.testing.fuzz adapter), bounded_allocator.zig,
│                       mutator.zig, targets/ (one per parser), world_gen.zig + properties_tests.zig (round-trip properties);
│                       the seed corpus and every reproducer are tests/fuzz/ (listed in tests/fuzz/corpus.zig)
├── harness/            the testing + debugging harness (core tier): state digest, event ring, injected input,
│                       .replay files, per-system frame timings, NaN/watchdog guards, golden pixels,
│                       the `tests/*.lua` runner, the perf monitor (perf.zig: the overlay's frames, the
│                       budget line and its one warning per sustained breach), the frame report (frame_report.zig:
│                       why a game is slow, in words), the pacing line (pacing.zig: how
│                       evenly a window host's frames reach the screen), the machine a bench
│                       baseline was recorded on (machine.zig; bench.judge decides if it answers here); docs/TESTING.md
├── runtime/            action_map.zig (the project's input map: named actions -> keys, mouse, gamepad), input_map.zig (the raw input every host feeds to scripts), sdl_keys.zig (keyboard + the process's controllers), standalone.zig (`zigame run`: the game window), frame_clock.zig (the window hosts' clock: the compositor's jitter filtered — docs/RENDERING.md -> "Smooth motion")
│                       and the players' side of it (docs/CONTROLS.md): player_settings.zig + player_options.zig (one player's own controls and
│                       options, a file beside the saves), action_context.zig, action_extras.zig, action_memory.zig and action_shape.zig (contexts,
│                       holds and combos, curves), one_hand.zig, control_rows.zig + control_listen.zig (what the controls page lists and waits for),
│                       button_names.zig, rumble_patterns.zig, trigger_feel.zig, pad_light.zig, gyro.zig, color_vision.zig, subtitles.zig, voice.zig
├── ui/                 SCREENS and widgets (docs/UI.md): the theme + its three presets, the
│                       strings table, the bindings, the pure layout pass, the focus walk, the
│                       stack of shown screens, and those rectangles through the editor's layout
│                       lint; the player's settings page, the picture for a button in a text, the
│                       subtitles' box. Core tier and pure — only the PAINTING needs a device
├── packages/           shared behaviours (docs/PROJECT_FORMAT.md -> "Packages"): package.json, the content hash, project.json's
│                       `packages` entries, the git fetch (through util/git_process.zig), laying a package down, verify, the packages this
│                       engine carries (builtin/: the templates' coins, camera and pickups) and the behaviour list the drawer offers
├── save/               saved games (docs/PROJECT_FORMAT.md -> "Saves"): the deterministic JSON format over `Variables` + `Persist` entities, and where a slot lives (the project, or the per-user data directory for a packaged game);
│                       progress.zig is the PLAYER's progress.json beside them (levels completed, bests, options — "Levels and progression")
├── net/                networking (docs/NETWORKING.md; core tier, a clock the caller advances): transport.zig (one datagram interface: sim_network.zig — latency/jitter/loss/duplication/reordering/bandwidth from one seed, a loopback at zero — udp.zig over std.Io.net with a reader thread, ws.zig for WebSocket, provider.zig for external connections), channel.zig (unreliable + reliable-ordered messages, acks, resends, the game identity in every header; fuzz target net_packet), session.zig (host/join, peer ids and player slots, pings with a tick estimate, timeouts, the host's relay), input_frame.zig (a player's tick as 24 bytes of the map's actions), input_wire.zig (the input message, lockstep's and rollback's: acks + the frames a link lacks, run-length coded; fuzz target net_packet), input_links.zig (what both models share of it: each peer's acks, the message a link is owed, the host re-encoding per client, the frame store), lockstep.zig + rollback.zig (two of the models; lockstep's tick rate is project.json's net.tick_rate), state_sync.zig + state_sync_host.zig + state_sync_client.zig (the third, host-authoritative, Phase 26: snapshots by priority, interpolation, the own player predicted; over replication.zig — what a `Replicated` sends, from the registry's descriptors — and quantize.zig), state_snapshot.zig (the Session's simulation state as bytes: ecs/world_snapshot.zig + scripting/snapshot.zig + the physics' own save, docs/PHYSICS.md -> "Going back a few ticks"), what state sync is made of besides: actions.zig + client_actions.zig + host_actions.zig + shelf.zig + done_once.zig (what a player does starts at once, the host confirms or refuses it, and what a rule does already is done once), cues.zig + host_cues.zig + client_cues.zig (what is only seen and heard), roster.zig + description.zig + host_roster.zig + client_roster.zig (what appears and what goes), relevance.zig + rooms.zig + sight.zig + sight_turns.zig + told_view.zig (who is told), lag_comp.zig + judge.zig + pose_shapes.zig + shot_log.zig (a hit judged where it was seen), driver.zig (one peer's frame loop, shared), sim_harness.zig (N Sessions on one project through the simulated network: `net_simulate` and the gate), live.zig (`zigame net host`/`join` on a Session over UDP); arena/ is a small networked game to copy, test_project.zig the physics-free two-player game the tests make, state_sync_test_project.zig the physics one; gate21_tests.zig and gate26_tests.zig (Knockabout) are the gates; bandwidth_tests.zig (lockstep, Swarmfall) and rollback_bandwidth_tests.zig (rollback, Afterimage and four peers) hold the bytes a second under ceilings
├── util/               blocking_io.zig (the one blocking std.Io), log.zig (the project logger: err is not counted in test builds), crash_report.zig (the opt-in, local crash report the binary's panic handler writes — docs/PRIVACY.md), tied_child.zig (a program that ends when zigame does, killed or not: an older zigame that plays a recording),
│                       jobs.zig (the deterministic job system, docs/SCALE.md: partitions by index, outputs per partition, reductions folded by the caller in index order — the same rows on 1 or 8 threads; the caller alone on a single-threaded build)
├── web/                the browser game (docs/WEB.md): game_host.zig (`web.Host`: one project driven a frame at a time), keys.zig + pads.zig (the page's keys and Standard Gamepad in the engine's names); host.zig is the wasm32-wasi module root (the `zigame_web_*` exports), NOT part of core — `core.web` is
├── schema/             JSON Schema export generated from the Component Registry
├── surface/            The public surface as text, each release's frozen (<version>.txt), and what a newer engine may change;
│                       the games older versions made are tests/museum/ (docs/TESTING.md -> "The museum")
├── templates/          embedded project templates (empty, sandbox3d, platformer, top_down_2d, platformer_game) and the example games (mushroom_forest,
│                       sky_climb, afterimage, seedworld, swarmfall, knockabout), loaded by project/templates.zig — docs/TEMPLATES.md
├── package/            packaging and publishing (docs/PACKAGING.md): bundle.zig, single_file.zig, the platform artefacts (mac_app, targz, deb, inno,
│                       linux), launcher.zig, update.zig, signing.zig, runtimes.zig + runtimes/ (the pin), workflow.zig, the publish_*.zig steps,
│                       butler_install.zig, authenticode.zig, pe_subsystem.zig, rename_running.zig, web.zig + web_archive.zig (`build --web`),
│                       notices.zig (THIRD_PARTY_NOTICES.md and zigame-LICENSE.txt beside every package)
├── platform/           window_sdl3.zig (Win32 / Wayland / X11 wgpu surfaces, and macOS's SDL CAMetalLayer — docs/RENDERING.md -> "The surface, per platform"), gamepad.zig (SDL3 controllers, hot-plugged), system_voice.zig (the machine's own voice, for menus read aloud), corner_radius.zig, wayland_frames.zig (the frame callbacks that keep a window on a hidden workspace from stopping the frame loop)
└── editor/             the shell: chat | preview panes over the Session, theme tokens, settings; gizmo.zig (pure drag/hit maths), shortcuts.zig (the one key table the handler and the F1 sheet share), context.zig (the shared Selection, the direct-edit captions, the play-mode edit log); asset_drop.zig + assets_sheet.zig + import_card.zig + asset_thumbs.zig (the drop target, `/assets` and the sidecar card — docs/ASSETS.md); reactions_editor.zig + input_sheet.zig + settings_sheet.zig (the row editor in the property grid, `/input` and `/settings` —); prefab_card.zig + prefabs_sheet.zig (the prefab card in the drawer and `/prefabs` with its drag-out —); features_sheet.zig + feature_door.zig + feature_find.zig + feature_needs.zig + help_menu.zig (`/features`, what zigame can do, from `project/features.zig`: its rows, the place each opens, the search, what this computer has for it, and the help button that leads there); tips.zig + tip_line.zig + whats_new.zig (one offer at the right moment, once, and what came with an update); tour.zig + tour_steps.zig + tour_place.zig + prompt_chips.zig (the first hour: the tour over both panes, its steps as rows of data and where a bubble goes, remembered as `tour_done` in `editor.json`, `/tour`, the help button and the F1 sheet open it, `ZIGAME_TOUR=0|1`; the project's `prompts.json` as chips in the empty chat that FILL the composer and never send —); appearance.zig + contrast_audit.zig (the interface size and high-contrast theme, and the audit that measures every text a frame draws —); keyboard_focus.zig (F6 between panels, the keyboard handed back when a panel closes, the focus ring every stop gets)
game/game.zig           starter game template (override with -Dgame=<path>)
web/                    the browser build's JS: zigame-webgpu.js (the engine's wgpu* calls over WebGPU) + wgpu-layout.js (generated); src/web/wgpu.zig is the wasm32 `wgpu` module it implements — docs/WEB.md -> "The WebGPU bridge";
                        index.html + zigame.js (the page runtime `zigame build --web` ships: GPU, game.tar or a project's files into memory over its own WASI, saves in localStorage, input, one frame per animation frame),
                        zigame-ui.js (paints the screens + HUD from zigame_web_ui()), zigame-typing.js (typing into a text field: input methods, a phone's keyboard, the clipboard), zigame-touch.js (the touch controls on a phone), zigame-net.js (joins a match over the page's WebSocket), zigame-audio.js (the AudioWorklet processor the game's sound plays through; zigame.js
                        pulls the mix into it 80 ms ahead — docs/WEB.md -> "Sound"), page.zig (the `web_page` module: the page files embedded for
                        `zigame build --web`, src/package/web.zig; the faces come from dvui_ds via src/web/faces.zig) — docs/WEB.md -> "The page"
vendor/zmath/           vendored zmath (path dependency)
vendor/zphysics/        vendored + ported zig-gamedev/zphysics (Jolt); PORTING.md lists the master edits
vendor/lua/             zigame's patch to Lua 5.4.8 (the instruction budget counted in the interpreter loop); PORTING.md
vendor/miniaudio/       vendored miniaudio 0.11.25 + stb_vorbis (one shared define list for translate-c and the C compile)
vendor/ufbx/            vendored ufbx 0.24.0: reads FBX and OBJ on import, linked into `zigame` and the full test binary only; PORTING.md
tools/                  zig + zig.cmd (run the pinned compiler), zig_bump.sh, verify.sh (the local verification: fmt, web-check, web-test, mac-check,
                        test, test:all; --core for fmt, web-check, test), devmode.sh (pinned URLs <-> sibling checkouts), agent_probe.sh (the REAL
                        Claude CLI through the agent host, costs money); perf_check/ (`zig build perf-check`: the engine's perf gate over tests/perf/*.json,
                        docs/TESTING.md); agent/codex_fake_model.mjs (the REAL Codex CLI through whole turns against a scripted
                        Responses-API model and a stand-in MCP server, scratch CODEX_HOME: no login, no paid turn),
                        gemini_fake_model.mjs and antigravity_fake_model.mjs the same for Google's two;
                        web/ (Node: gen-wgpu.mjs regenerates the wasm32 wgpu module + layout table, check.mjs is the WebGPU bridge's check;
                        digest_check.mjs + play_check.mjs are the web game's checks, audio_check.mjs its sound in Chrome, gate.mjs the browser gate over the PACKAGED folder
                        (firefox_check.mjs runs it in Firefox through bidi.mjs, the WebDriver BiDi client; safari_check.mjs in Safari through webdriver.mjs, the classic
                        WebDriver client; webkit_probe.mjs asks WebKit), embed_check.mjs the same game
                        as itch.io serves it (the ZIP on another origin, in an iframe behind "Run game"; itch_host.mjs is that shape), net_check.mjs a page in a native host's match (net_module.mjs is
                        the page's module in one, without a browser), page-tests.mjs the page's
                        runtime under Node (stub.mjs builds src/web/stub_game.zig, the stand-in module), serve.mjs plays a project in a tab, run_wasi.mjs runs a wasm32-wasi test binary)
                        changelog/ (Zig: keeps CHANGELOG.md from the Conventional Commits, `zig build changelog`) and docs_site/ (Zig: a Markdown renderer,
                        the docs site and its link checker, `zig build docs-site`) — the release tools
docs/                   one doc per subsystem (AGENTS.md -> "Read before...")
CHANGELOG.md            Keep a Changelog, kept by tools/changelog (only ever adds; a sha anywhere in it counts as recorded)
.claude/                skills/ and agents/
.github/workflows/      ci.yml — a pull request's checks and the night's (docs/TESTING.md → "CI"); release.yml — an engine release on a v* tag
```
```

### Module layering

`engine.zig` is the public API games import as `zigame`. Pick the smallest layer you need:
`core.zig` (ECS, math, components, serialization, schema, project; zero C deps; the only thing
`zig build test` compiles of the engine), `scene_mod.zig` (adds Camera/Light/Mesh), `engine.zig`
(everything). `build.zig` exports `engine.zig` as the module `zigame`, so a program in another
repo can depend on this one by path (`.zigame = .{ .path = "…/zigame" }`) and import the engine
as a library: CharLab's app does (`~/dev/charlab/app`), with the editor's theme
(`editor.theme_dvui`), its pane test harness (`editor.pane_test_harness`),
`util.program_path` and `util.libc_environ` exported for it.

### The Game interface

A game is a struct with `init(allocator) !Game`, `update(*Game, dt) !void`, optional
`render(*Game) !void`, `deinit(*Game) void`; `zigame.game.run(Game)` hosts it in the editor
on the project in the current directory (with `render`) or ticks it headless. See
`game/game.zig` (built as `zig-out/bin/game-template`; `-Dgame=<path>` builds another).

### The ECS and the Component Registry

The registry is the spine: inspector, serialization, the generated JSON Schema, the MCP
tools and the Lua bindings all read the same `FieldDescriptor` metadata. A built-in
component is a file in `src/components/` exposing `fields` + `meta =
component_meta.describe(T, .{ .name, .category, .description }, &fields)`, registered in
`registerBuiltins()` (the `/ecs-component` skill scaffolds one). `describe` fills every
descriptor's `offset`/`size` (plus string `capacity` + `len_offset`, `enum_names`, int
`signed`) from the struct at comptime and captures `T{}` as `default_bytes`, so a descriptor
naming a field that does not exist, or with the wrong type, is a compile error. Storage
conventions: vectors and colors are `math.Vec`; strings are `[N]u8` plus a `u8` length field
named in `.len_field`; enums are `enum(u8)` with tags `0..n-1`; entity refs are `Entity`. A
field that only changes what is drawn (a crowd's followers, its impostor distance) sets
`.presentation = true`: the state digest skips it, so it never splits two machines'
digests or breaks a replay. A scene file writes components in registry order and each one's
fields in descriptor order (`scene/serialization.zig`), so a new built-in component registers
**after** every existing one and a new field is appended to its component's list: existing
files keep their order.

The World keeps every component type in one `ErasedStore` (raw bytes) shared by the
comptime API (`setComponent(entity, T, value)`, `getComponent[Mut]`, `entitiesWith(T)`) and
the runtime API driven by a `*const ComponentMeta` (`ensureComponentByMeta` adds with
defaults, `getComponentByMeta[Mut]`, `removeComponentByMeta`, `hasComponentByMeta`,
`componentsOf(entity)`, `entityIterator()`, `createEntityWithId`, `clear`);
`ecs/field_access.zig` reads and writes one field through its descriptor.
`World.write_revision` is bumped by every call that writes or hands out a mutable pointer,
never by a read, and is unique across worlds; the same calls note **which entity** they
wrote, so `world.changesSince(T, revision)` names the entities whose `T` was set, handed out
for writing or removed since a revision, and `entityChangesSince` the ones made, destroyed,
renamed or reparented. What a refused action did is put back through the same calls
(`ecs/world_journal.zig`), so that is named too.
A reader keeps the revision of its last look, and there may be any
number of readers; `.all` means "look at everything" (a cleared or restored world, a store
handed out whole, another world's revision). The stamp sits beside the row's slot in the
store's index (`ecs/change_stamps.zig`): two writes to note, nothing for a reader of the
row. `World.idLimit()` is one past the highest alive id in O(1). Ids are recycled through a free list kept as runs, and who is alive is a
flat array for the dense ids a game uses and pages of 256 ids past them
(`ecs/entity_table.zig`): an id a file names far past the rest costs its page, never a slot
for every id below it. ⚠ A new `World` method must join a table in `ecs/world_revision_tests.zig`
or that file fails to compile; never write straight into `world.names`/`parents`/`children`
(it bypasses the revision the world-matrix pass skips on). `Spinner`
(`components/spinner.zig`, `spinner.tick(&world, dt)`) was the first data-only behaviour.

Key types: `math.Vec` = `@Vector(4, f32)`; `math.Mat` = `[4]F32x4` row-major (transpose
before GPU upload with `math.matToColMajor`); `Transform` = position + quaternion + scale;
GPU structs are `extern struct` with plain `f32` fields and `comptime` size asserts.

## Target layout (one binary)

```
zigame                       one executable: `zigame <cmd>` CLI, `zigame editor` GUI, `zigame run` game
├─ src/ecs math scene gpu procgen platform components   the engine                 exists
├─ src/project/   project.json, scenes/, assets/ loader; validation; embedded templates
│                 (src/templates/); the engine-written agent files; file watcher   exists
├─ src/schema/    JSON Schema generated from the Component Registry                 exists
├─ src/surface/   The public surface, frozen at each release and compared         exists
├─ src/knowhow/   the index `how_to` answers from: registry, tools, docs, shipped games,
│                 and what zigame can do (project/features.zig, facts.zig)         exists
├─ src/ops/       api.zig (the contract) + Session: ONE function per operation;
│                 mailbox proxy for worker threads                                  exists
├─ src/cli/       `zigame new|editor|run|check|screenshot|scene|mcp|schema` 1:1 onto ops  exists
├─ src/mcp/       MCP server (Streamable HTTP on 127.0.0.1) — tools/resources generated
│                 from api.zig; `zig build mcp-stub` for interop tests               exists
├─ src/image/     PNG and JPEG codecs (textures, screenshots), Radiance HDR           exists
├─ src/agent/     api.zig (the contract) + adapters: claude first, codex, gemini, antigravity
├─ src/editor/    the shell: chat pane, preview pane, inspect drawer, first run     exists
├─ src/scripting/ Lua 5.4 runtime (one sandboxed state per World) + bindings generated
│                 from the Component Registry; part of the core module, driven by
│                 `Session.tick`; docs/SCRIPTING.md is the Lua API              exists
├─ src/native/    a project's `src/` (Zig) built by the pinned compiler into a shared
│                 library against a versioned C ABI (sdk.zig is both the project's API
│                 and the ABI), registered after the built-ins, ticked in the fixed
│                 step, rebuilt on a person's action with the world kept  exists
└─ (dvui-ds)      design system (+ chat widgets) — its own public repo, pinned by hash  exists
```

**`ops` is the only place behaviour lives.** UI, CLI and MCP are thin adapters that
validate input and call an op. Tests call ops directly. Adding a capability is the checklist
in AGENTS.md → "Adding a capability": one op, one CLI subcommand, one row in `api.tools` (the
MCP tool and the CLI help derive from it), one test, one `/` row in the chat.

### Threading

- Main thread: SDL3 events, engine tick, render, dvui frame. The ECS is single-threaded and
  lock-free by construction.
- Worker threads: the MCP HTTP listener, the agent process reader (stdout JSONL), the file
  watcher. They never touch the world; they enqueue **commands** onto a main-thread queue
  and wait on a reply slot. Ops run between frames, deterministically.
- Screenshot: read back the preview texture at end of frame, encode PNG on a worker, return
  the path (or base64 for MCP).

### The tick order

One frame of simulation is `ops.Session.tickSystems`, and the order is a contract
(the reasons are in docs/PHYSICS.md → "Where physics runs in a frame"):

```
injected input   what `inject_input` queued is down for the whole frame
controls         each player's keys, buttons and sticks go through their own map
                 and are the game's ACTIONS from here on (in a match the tick's
                 frames set them, in a replay the recording's action rows, where
                 it has them); then what each player has in their hands, the next
                 beat of a rumble, whose controller went, who came and who left
                 (docs/CONTROLS.md).
                 Before `ui`, so the screen one of these asks for is up, and has
                 frozen the world, in the same frame
ui               the shown SCREENS (docs/UI.md): the pause key, the focus walk, a
                 click, and the reaction rows those raise. FIRST, so a menu shown
                 by the key pressed this frame freezes the world in the same frame
                 and a button pressed this frame is not also a jump; and a screen
                 that captures input has already muted the game's own actions.
                 What is up now is then read aloud, to a player who asked for it
movers           the bus opens; every Mover that MOVES (waypoints, oscillate,
                 rotate) moves — before physics, so the step carries a lift's
                 riders to where the lift is drawn this frame (docs/PHYSICS.md →
                 "Moving platforms"); `behaviours.beforePhysics`
quests           what was asked of each, and the steps whose conditions hold (docs/STORY.md →
                 "Quests"); the events a step waits for are counted as they are told
conversations    every Talk that is on: what the players answered, and what its next line
                 does (docs/STORY.md → "Talk"); before the time lines, as one may wait for it
time lines       every playing Timeline's clock runs and tells the open bus its events;
                 its keys, clips, effects and actors are what the new time says
                 (docs/STORY.md), so a gate a key opens carries who stands on it too
                 ↑ …and everything from here to `Spinner` is SKIPPED entirely
                   while a shown screen has `pauses_world` on
navigation       the voxel chunks a body may stand on are built, then the ground
                 that changed (a few tiles), then every NavAgent finds its way,
                 steps round the others and asks for this frame's velocity — before
                 physics, which moves the bodies (docs/NAVIGATION.md)
physics          sync → step → write-back → collision events + ground state
behaviours       CharacterBody  landed / fell   (physics already said so)  ─┐
                 Ragdoll        ragdoll_hit / _fell / _settled / _up       │
                 Mover look_at  (faces where its target is this frame)      │
                 SpriteAnimator clip_end                                    │
                 Timer / Lifetime                                           │
                 Spawner / Shooter               (…then things are made…)   │
                 Projectile / Hitbox / Health    (…then things are hurt…)   ├ components/
                 Trigger / Checkpoint / Switch / Door  (…volumes notice…)   │ behaviours.zig
                 Collectible / SceneLoader / Music / Respawn                │
                 FollowCamera                    (…the camera looks last)   │
                 reactions.run drains the bus                               │
                 reap: what died or was taken is removed                   ─┘
native           the project's own systems (src/), in the order its
                 `systems` lists them — engine extensions, so after the
                 behaviours and before the scripts; timed in `behaviours`
scripts          on_update, timers, coroutines
labels           {name} bindings resolve from the game's Variables, and @key
                 through the project's strings table
screens          every shown screen's Text, Button and Bar resolve against the world
                 as it now is, so a health bar is this frame's health
animation        each AnimationStates machine steps and chooses the clips; Animator.time and
                 each AnimationLayers row's clock and fade advance; then each LimbIk limb
                 reaches, plants or steps and the body follows it
particles        emitters simulate
effects          every effect that plays takes its step (docs/EFFECTS.md → "How it
                 runs"), after all that moves: one on a hand is where the hand is.
                 What it starts, lights and sounds; its particles move on the
                 graphics card, and only where they are drawn
Spinner          (superseded by Mover in `rotate` mode; skipped on an entity
                  that has one)
film             a time line's camera looks at where everybody is by now, and what its
                 keys hold in place is put back where physics or a script moved it
subtitles        the words of the sounds that start below go up in the same frame
audio            last: every Transform is final, so a spatial sound is placed right;
                 after it the controllers are told what the frame made of their
                 triggers and lights (a rumble goes out as it is asked for)
```

The order **inside** the behaviour phase is a contract too, for three reasons:
motion comes first so every volume test that follows uses this frame's
positions; damage comes before the volumes so a `Switch` in `hit` mode sees the
hit that just landed; and the camera comes last so it never trails a frame
behind what it is watching.

**The event bus** (`components/event_bus.zig`) is what the behaviour phase is built
on. Components emit typed events (`enter`, `exit`, `stay`, `hit`, `timer`, `death`,
`collect`, `variable`, `arrived`, `loop`, `spawned`, `fire`, `clip_end`, `click`,
`focus`, or a
custom name — `landed`, `fell`, `ragdoll_fell`, `respawn`, `opened`, `closed`,
`scene_loading` are some the built-ins emit) carrying a source entity, an other entity
and a number; `reactions.run` drains that queue in emission order and runs the
matching `Reactions` rows of the entity the event is **about**, in registry order and
then row order — which is what makes two runs of the same game agree on their state
digest. Anything emitted *during* the drain (an `emit_event` row, a script's
`zigame.emit`) is delivered at the start of the **next** frame, so a row that emits
what it reacts to costs a frame per hop instead of hanging the tick. (What a player's
action says is answered by the rows in the action, 32 hops at most, so that it can be
taken back with it: docs/NETWORKING.md → "Predicted actions".) Every drained
event is copied into the harness event trace and handed to the Lua bus, so
`zigame.on`, `zigame events` and `t.events{}` all see the same events the reactions
saw. A `load_scene` reaction leaves a request the Session performs after the frame:
a world cannot be replaced while it is being walked.

### Native code

A project may carry Zig: `src/root.zig` imports the SDK (`src/native/sdk.zig`, written into
`.zigame/native/zigame.zig`) and declares components and systems. `Session.openWith` builds it
with the pinned Zig (`zig build-lib -dynamic -O ReleaseSafe`, cached by a content hash) and
loads it (`native/library.zig`: `LoadLibraryW` / `std.DynLib`); the library's one export hands
over `extern struct` descriptors the engine checks and COPIES into its own memory
(`native/module.zig`), registered after the built-ins, so every registry-driven door takes them.
A system runs inside a `__builtin_setjmp` guard (`native/guard.c`): the SDK's panic handler
returns there and the module faults instead of the process dying. After open, only a person's
action builds (`build_native`: `/native`, `zigame native`, the approved tool) — the watcher
marks `src/` stale and nothing more, because native code runs outside the Lua sandbox and the
agent CLI's permissions. A rebuild swaps libraries in place with the world kept. A bundle
carries the library built for its target in `game/.native/`, and a launched game only loads it.
The browser's route is link time (docs/WEB.md → "Native code"). Everything above the loader is
core tier; docs/PROJECT_FORMAT.md → "Native code" is the reference. A sandboxed form any project
could run, the same Zig as a WebAssembly module, is a Proposed design, not built:.

### Preview rendering

`ForwardPipeline` renders to an offscreen wgpu texture sized to the preview rect; dvui shows
it as an image. Needs one small addition to the dvui wgpu backend: wrap an existing
`WGPUTextureView` as a `dvui.Texture` (today it only creates textures from pixels). The same
texture feeds screenshots and play mode. Two cameras: editor fly camera and the scene's game
camera; the toggle picks which view matrix the pipeline uses.

**Play mode:** snapshot the world (serialize to memory) on Play, run game systems and Lua,
restore on Stop. **Standalone:** `zigame run` runs the same engine without the editor pane;
`-Deditor=false` strips dvui and the agent host from the binary. Both windows configure the
swapchain in a format the surface offers and reach any other through one present pass
(`gpu/surface_format.zig`, `gpu/surface_present.zig`; docs/RENDERING.md → "The swapchain").

### Project format

```
MyGame/
  project.json       name, engine version, default scene, agent settings (allow rules), template id
  scenes/main.json   entities + components; validated against the registry schema
  scripts/*.lua
  assets/            glb/gltf, png, wav … hot-imported, cache in .zigame/cache
  .zigame/           cache, exported JSON Schema for every component, logs, agent-system.md (gitignored)
  .claude/           CLAUDE.md written by the engine ("Always allow" is remembered per USER, outside the project)
  .git/
```

The engine **writes the agent's instructions** (`CLAUDE.md`, `AGENTS.md`) into every
project: what the project is, the file formats, the MCP tools, how to verify. A terminal
`claude` session in the folder gets the same experience as the built-in chat because both
talk to the same MCP server and the same files.

### Agent host

The chat pane hosts a coding agent CLI as a child process — the user's own, not one we
ship. Claude Code first, then the Codex, Gemini and Antigravity CLIs. The Claude facts below were
verified against the Claude Code docs on 2026-09-02; the flagged items were the risks and
are settled at the end of this section. 

**Spawn (per project session):**

```
claude -p \
  --input-format stream-json --output-format stream-json \
  --include-partial-messages --replay-user-messages --verbose \
  --mcp-config '{"mcpServers":{"zigame":{"type":"http","url":"http://127.0.0.1:PORT/mcp"}}}' \
  --permission-prompt-tool mcp__zigame__approve \
  --permission-mode default \
  --settings <state>/zigame/claude/settings-PORT.json \
  --append-system-prompt-file .zigame/agent-system.md \
  --session-id <uuid>            # or --resume <id> on relaunch
```

- **stdin, one JSON object per line per turn:**
  `{"type":"user","message":{"role":"user","content":"…"}}` (content may be an array of
  text and image blocks for screenshot attachments). Several turns per process are
  supported: the docs describe queued messages starting new turns under
  `--input-format stream-json`.
- **At start-up** the host writes two control requests, `initialize` (its answer lists the
  models) and `mcp_status` (its answer says whether the engine's server connected). Claude Code
  prints nothing, not even `system/init`, until it is sent a line, so these answers are what
  makes the session ready (`stream.startup_requests`).
- **stdout, JSONL:** `system/init` (carries `session_id`, tools, MCP status, capabilities)
  → `stream_event` deltas → `assistant` → `user` (tool results) → … → `result` ends the
  turn. Subagent traffic carries `parent_tool_use_id`.
- **Approvals:** `--permission-prompt-tool mcp__zigame__approve` routes every prompt to our
  MCP server. The engine shows an approval card and the tool returns
  `{"behavior":"allow","updatedInput":{…}}` or `{"behavior":"deny","message":"…"}`.
  **"Always allow" is remembered by the engine, per user and project, for the TOOL**:
 the click writes the tool into this user's `permissions.json`
  (`project/permissions.zig`, beside `trusted.json`), and the approve bridge
  (`AgentSession.alwaysAllows`) answers it on the MCP thread before any card — for Claude
  Code and Codex alike, in an untrusted folder too. The CLI is sent the same allow as
  Allow once: no `updatedPermissions` rule, nothing in `.claude/settings.local.json` (until
  before that the editor sent an `addRules` rule there, which a clone could ship pre-filled and an
  untrusted `--setting-sources user` session never read). Per tool, never per payload:
  echoing the provider's own `permission_suggestions` scoped a rule to the exact arguments,
  so a second `compare` with different ids asked again (gate run 2026-09-04). The hosts keep
  no granted set, so a removed answer is honoured on the next call.
  The **auto-approve allowlist is derived from `ops.api.tools`**, not hand-written: a tool
  that neither mutates nor requires a human is allowlisted by construction, plus the
  `auto_approved_mutators` that the checkpoint history can undo (every project edit).
  `AskUserQuestion` arrives the same way with a `questions` array and is answered with
  `{"questions":…,"answers":{question:label}}`.
  ⚠ The prompt tool's exact input field names are documented for the SDK callback
  (`toolName`, `input`, `suggestions`), not for the MCP tool. Verify on first integration.
  Documented fallback: a `PreToolUse` hook (`zigame approve-hook`) that blocks on an HTTP
  call to the editor and returns the decision.
- **Interrupt:** the SDK's `interrupt()` is in-band and the CLI advertises
  `interrupt_receipt_v1`, but the raw stdin message is not documented. Read it from the
  open-source SDK package; fall back to SIGINT (documented, awkward on Windows).
- **Sessions:** read `session_id` from `system/init`, store it in `.zigame/`, `--resume` on
  relaunch, `--fork-session` for "try on a branch". The CLI keeps the conversation; what the
  pane showed is the editor's own, in `.zigame/chat.jsonl` (`editor/chat_log.zig`).
- **Context injection:** selection, last screenshot path, recent errors go into the user
  message as a prefixed block; the system prompt file carries the standing rules.

**AgentHost trait** = `spawn(config)`, `send(turn)`, `poll()`, `interrupt()`,
`answer(approval|question)`, plus a `capabilities()` value.

**Three adapters:** `claude.ClaudeHost`, `codex.CodexHost` and
`gemini.GeminiHost`, chosen by `agent.Host` (a tagged union — the MCP `approve` bridge needs
the concrete type). They do not have the same shape, and that is the point of having more
than one. Google's two CLIs speak one protocol (ACP), so `GeminiHost` runs both, and a table says
what each does its own way (`acp_cli.Cli`):

| | Claude Code | Codex CLI | Gemini CLI | Antigravity CLI |
| --- | --- | --- | --- | --- |
| Process model | **one per session**, turns on stdin | **one per turn**: `codex app-server` (JSON-RPC on stdin and stdout), or `codex exec` in a project not trusted | one per session (`gemini --acp`, JSON-RPC on stdin and stdout) | one per session (`agy acp`, the same) |
| Resume | `--resume <uuid>` | `thread/resume <thread-id>` (`exec resume <thread-id>` through exec); a thread becomes the session's once Codex takes a turn in it | `session/load`, else a fresh session that says so | `session/resume`, else the same |
| Interrupt | in-band `control_request` | kill the turn's whole process tree, never waiting on the frame | in-band `session/cancel` | in-band `session/cancel` |
| Approvals | `--permission-prompt-tool` → our MCP `approve` | PermissionRequest `mcp_tool` hook → our MCP `approve`, under `--approve-for-me`, trusted via `codex app-server hooks/list`; the allowlist is the server's `default_tools_approval_mode = "approve"` with the tools that still ask named as `auto`, so the command line does not grow with the tools it approves | `session/request_permission` to the host, which calls our MCP `approve` itself; what asks is the editor's own policy file | the same request, with the call's exact arguments; what asks is the CLI's mode `default`, set before the first message and again whenever the CLI leaves it |
| MCP config | `--mcp-config` JSON on the argv | `-c mcp_servers.zigame.url=…` per invocation | in `session/new` | in `session/new`, under a name of the project's own: a server the person called `zigame` would answer instead |
| Tool prefix | `mcp__zigame__` | `zigame__` | `zigame__` | `mcp__zigame__` |
| Cost | `total_cost_usd` — the conversation's RUNNING total; a turn's cost is the step (`turn_usage.Meter`) | tokens only: `thread/tokenUsage/updated`, its `last` counted once per new `total` (`turn.completed.usage` through exec) | tokens only | tokens only |
| Read-only turn (Explain) | `set_permission_mode` → `plan`, back after the `result` | that turn in `--sandbox read-only` | `session/set_mode` → `plan`, back before the next turn | the host refuses all but reads (the CLI's own `plan` writes files) |
| Plan turn ("Plan first") | as Explain, until `ExitPlanMode` reaches `approve` → the plan card; a CLI started with every prompt skipped does not ask the bridge, so the `PreToolUse` hook refuses its own file and shell tools (`Hooks.turn_gate`) | not offered (`plan_turns = false`) | not offered | not offered |
| Models (the picker) | family aliases → `--model` | `debug models --bundled` catalog → `-m` | the CLI's default only | the session's list, each with its levels → `session/set_config_option` |

Antigravity CLI goes on without being asked when a command it left running ends. The host shows that
as a turn of its own, which ends by silence, since the CLI marks no end (`quiet_after_words_ms`).
A refused call, though, ends its whole turn, and its model hears no reason: the host sends the same
turn on with the reason (`GeminiHost.sendOn`), five times in a row at most while nothing else runs.
It asks about a command, but not about what it types into one that is running (`manage_task`), a web
search or a note in its own folder. The chat shows them all. What the person always denies ends the
turn, as typing does in a read-only one (`ranUnasked`); a note changes nothing of theirs and ends none.

Every host writes its child's stdin through `agent/stdin_writer.zig`: a thread per child writes in
order, and the frame only queues (a pipe holds 4 KiB on Windows). Every host runs its child in a
process group (POSIX) or a job object (Windows) of its own and kills it whole, never waiting on the
frame (`agent/process_tree.zig`). On Windows the job also ends the tree if the editor ends, even by a
crash; a child that ends by itself leaves what it started running, as on POSIX. There an agent CLI's
commands lead groups of their own, which a kill does not reach. So one of Google's that stays when its
input closes gets a SIGTERM first, on which it ends them, and Antigravity CLI's command sandboxes, which
it can leave behind on Linux, are ended before its input closes (`Cli.endHelpers`).

Every one of those differences is declared in **`api.Capabilities`** (on the vtable, with
Claude-shaped defaults) and read from the host. Nothing in `src/editor/` tests
`provider == .claude`; the status line, the Stop button's meaning, the tool-card name and
whether an approval card can appear all come from the capability. Adding Codex is what
turned the trait from "a Claude-shaped hole" into a trait: one process per turn, no
interrupt and no approval hook each broke an assumption the editor had been making silently.

**Provider selection** (`src/editor/agent_session.zig`): `--agent`/`Options.provider` →
`.zigame/agent.json`'s `provider` → `project.json`'s `agent.provider` (read as raw JSON;
`project.Manifest` does not model the key) → of the CLIs that work, the one used last on
this computer. The recorded `provider` is what stops a resume crossing providers. Which CLIs
are here, whether each works and what a person does next is `src/agent/setup.zig`'s one
answer, looked up on a thread beside the window; the card in the chat (`src/editor/agent_card.zig`),
`zigame agent-setup` and `zigame doctor` all ask it. `setup_offers.zig` is what each maker
charges, `maker_install.zig` runs its installer, `setup_trouble.zig` has every failure's
sentence and next step. Git comes the same way (`setup_git.zig`, `src/editor/git_card.zig`,
`zigame agent-setup git`).

**Accounts** (docs/EDITOR.md → "Your accounts"): `ways.zig` is every way into an agent, one table
behind the card, Settings and the command line. `accounts.zig` keeps the person's accounts in their
own folder, and `launch.zig` makes one a `SetUp`: the program, folder, variables and arguments an
agent starts with. **Every start of an agent goes through `launch.zig`**, a status question and a
sign-out too, or another account than the chosen one would run; `launch_scan_tests.zig` looks
through `src/` for one that does not. What a secret holds is hidden in every line a program prints, in the log
and in a crash report (`util/secret_words.zig`). Which account a project uses is in the person's file by
the project's path, never the project's own word: a cloned one could name an account otherwise.

**Implemented:** `src/agent/` (the trait as `api.AgentHost`, the three adapters, the Claude
stream parser, discovery) and `src/editor/agent_session.zig` (the editor's session:
discovery, `.zigame/agent.json`, the instructions file, the `approve` bridge) with
`src/editor/chat_pane.zig` rendering the stream. The two flagged unknowns above are
settled: the prompt tool's fields are `tool_name` / `input` /
`tool_use_id` (snake_case) and the interrupt is the in-band `control_request`; the
`PreToolUse` hook fallback was not needed. Codex's protocol is verified there too. **Gemini's
was read from the published 0.73.0 package and checked with it offline**, against a scripted
model: no turn has run with a real key or licence. Antigravity's was recorded from the published
1.6.3 the same way; what a signed-in account may say differently is `antigravity_acp.guesses`.

### MCP server

HTTP on `127.0.0.1:<port>` (port in `.zigame/`), also reachable by a terminal `claude` via
the project's `.mcp.json`. Tools (v1): `list_entities`, `get_entity`, `spawn`,
`set_component`, `remove_component`, `rename`, `destroy`, `load_scene`, `save_scene`, `screenshot`,
`play`, `pause`, `stop`, `step`, `logs`, `check`, `approve` (permission prompt tool).
Resources: `zigame://scene`, `zigame://schema/<component>`, `zigame://logs`. A resource
read changes nothing: `zigame://scene` is the `sceneJson` op — the bytes a save would write,
written nowhere. (It was a `save_scene` into `.zigame/scene.json`, and a save remembers its
path: after one read every checkpoint wrote the git-ignored cache and the real scene never
changed again — docs/REVIEWING.md.) Tools that
mutate are annotated; destructive ones (`destroy`, `save_scene` over an existing file) are
marked as requiring user interaction so the allowlist can never auto-approve them.

## Toolchain and dependencies

- **Zig master, pinned to an exact dev build in `.zigversion` (Accepted):**
  `tools/zig` runs it, never the one on your `PATH`. Bump roughly every three weeks with
  `task zig:bump` (download it, update the pin, refresh every URL dependency
  hash, run the matrix) and the `/zig-toolchain` procedure, whose migration table records
  what each bump broke. Never float: two machines on different masters produce phantom
  breakage. CI installs the pin. Every third-party build script in the tree is ported and
  owned in a fork.
- **Dependencies by URL + hash, not submodules.** Forks are public GitHub repos
  referenced as `git+https://github.com/Lightning-Studio-Soft/<repo>#<sha>` in `build.zig.zon`. This repo
  pins `dvui_ds` by URL + hash (lazy) and `zmath` by path (`vendor/zmath`); everything else
  (dvui, zig-sdl3, zwgpu) is pinned inside dvui-ds, which re-exports the wired modules. A Zig
  bump changes package hashes: the error `hash mismatch: manifest declares X but the fetched
  package has Y` is fixed by writing Y into the named `build.zig.zon`, repeated until clean.
  Packages land in the git-ignored `zig-pkg/`.
- **wgpu-native:** `zwgpu` fetches the prebuilt release archive for the target
  (v29.0.1.1, 2026-06-23: Windows MSVC and GNU, Linux manylinux, macOS 10.13+) as lazy
  dependencies. For x86_64 Windows GNU and x86_64 Linux, the two we ship, it is our own build of that
  version, made on GitHub from the upstream tag with one patch: a graphics card that is busy no longer
  counts as lost (zwgpu's `native/README.md`). The others are upstream's. It links the static
  library plus the platform system libraries, and exposes the translate-c module. No `/usr/local` paths.
  On Windows build for the default `x86_64-windows-gnu`: msvc Debug links are broken by a
  Zig bug.
- **SDL3:** via the `zig-sdl3` package, which builds SDL from source through our fork of
  `castholm/SDL`: one patch, so a double-click on a window's draggable area maximizes or restores it
  on Wayland and X11, as it does on Windows and macOS. Keep the `zig-sdl3` fork only while upstream
  lags on Zig master, and the SDL fork only until upstream SDL does this.
- **dvui:** the fork merged upstream main once (done 2026-09-02; upstream has no wgpu
  render backend, so ours stays a fork feature) and is owned since, pinned by dvui-ds.
- **Lua:** the `ziglua` package (module `zlua`, pinned by commit) builds Lua 5.4 from
  source, so the core module still needs no prebuilt library and `zig build test` covers
  scripting. Bump its pin only together with `.zigversion`.

## Platform matrix

| | Windows 11 | Linux (Wayland/X11) | macOS |
| --- | --- | --- | --- |
| Surface | Win32 HWND branch added 2026-09-02 in `window_sdl3.zig` and dvui-ds `gpu.zig` (unverified until the zwgpu port lands) | exists | CAMetalLayer via SDL3; built and run natively on an Apple M5, 2026-11-11 (docs/RENDERING.md → "The surface, per platform") |
| wgpu-native | prebuilt msvc/gnu | prebuilt | prebuilt |
| Phase | 0 | 0 | 1 |

## One build, six repos

Moved from AGENTS.md.

| Repo | What | Consumed how |
| --- | --- | --- |
| **zigame** (this) | engine, game runner, editor shell | `build.zig` at the root |
| **Lightning-Studio-Soft/dvui-ds** | design system: widgets, tokens, SDL3 platform backend, wgpu app runner, storybook, headless screenshots | `build.zig.zon` URL + hash (lazy) — it **re-exports** the wired `dvui`, `sdl3`, `wgpu`, `dvui_sdl3_backend`, `dvui_testing` modules; this repo never builds its own dvui |
| **Lightning-Studio-Soft/dvui** (fork) | immediate-mode UI + our wgpu renderer, SDF rects, CPU-raster testing backend | pinned by dvui-ds |
| **Lightning-Studio-Soft/zig-sdl3** (fork) | SDL3 bindings; builds SDL from the fork below | pinned by dvui-ds |
| **Lightning-Studio-Soft/SDL** (fork of castholm/SDL v0.5.3) | SDL 3 packaged for Zig's build, with the title-bar double-click patch | pinned by zig-sdl3 |
| **Lightning-Studio-Soft/zwgpu** | wgpu-native binding: prebuilt v29 archives per OS (two of them our own build), translate-c | pinned by dvui-ds |

`zmath` is vendored under `vendor/zmath` (path dep, MIT, ported to master), beside
`vendor/zphysics` (Jolt, with its `PORTING.md`), `vendor/miniaudio` and `vendor/ufbx`. There are **no git
submodules**; a fresh clone needs only the pinned Zig. For design-system work, clone
`dvui-ds` next to this repo and bump the hash
here after pushing (`zig fetch git+https://github.com/Lightning-Studio-Soft/dvui-ds.git#<sha>`).

