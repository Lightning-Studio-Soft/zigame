# Changelog

All notable changes to the zigame engine. The format is
[Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/), and the engine's version
follows [Semantic Versioning 2.0.0](https://semver.org/spec/v2.0.0.html): from 1.0.0 on, only a MAJOR release may
break a project, a script or a tool contract; a MINOR release adds and a PATCH release fixes.

Entries come from the commit history's Conventional Commits prefixes — `feat` is Added, `fix`
is Fixed, `perf` and `refactor` are Changed, `revert` is Removed; `docs`, `test`, `ci`,
`build` and `chore` commits are left out. `tools/zig build changelog` adds the commits since
the newest release's tag that this file does not name yet, and never touches a line it did not
add: reword, merge or reorder entries freely as long as each keeps its commit's sha, and put a
sha in the skip comment below to leave a commit out. A line that merges several commits may
keep their shas in an HTML comment at its end, which a rendered page does not show (a sha with
no digit in its first seven characters needs more of them).

The repository starts at 1.0.0, one commit tagged `v1.0.0`, so the 1.0.0 section names no
commits; the next release lists the commits since that tag.

<!-- changelog: skip d4ccf6c 619b8b1 511e44d4f c33b0de09 1fdb31e0e a85f19be8 07a007b73 a22a1aa19 ec55ec342 ac1212c6c 3c6110a21 ccd50a0cf 284a46567 1f4328ae6 4e5ef7572 3caccf079 -->

## [Unreleased]

## [1.1.0-rc.4] - 2027-01-03

This candidate has everything of the three before it and of 1.0.3, whose sections follow; it is not said
again here. What a game made with 1.0 notices once you upgrade it is at the end of **Changed**.

**Known fault, to be mended before 1.1.0:** on a Windows computer without a graphics driver, a scene that needs longer than about a second for each picture takes up more and more memory while it is open, in the editor about 1 GB a minute. Version 1.0.3 has this fault too.

### Added

#### The editor and the agent

- **A first start without a form:** **Make my first game** opens an empty world at once, and an agent that works is used. Without one, a card in the chat asks which account you have, recommends an agent with its price, installs it and signs you in. Git comes the same way, and `zigame agent-setup` and `zigame doctor` do it in a terminal. <!-- 9e02d90d9 244d0dd51 -->
- **More ways to sign in, and more than one account:** a code on another device, an API key, a gateway, Amazon Bedrock or Google Cloud, as far as the agent takes each. Keep several accounts of one agent, each with its own program, variables and models (Settings → Coding agents); secrets stay out of logs and games. <!-- 244d0dd51 -->
- **Antigravity CLI is the fourth coding agent:** a free Google account is enough, within a weekly limit. Pick it on the setup card or in the model picker (`--agent antigravity` in a terminal). It starts only in a project you trust. <!-- 0c64b6d9f -->
- **A tour that shows what zigame can do:** a few bubbles at your first launch, then four short chapters: `/tour making`, `playing`, `agent` and `sharing`. Each step opens the real place and points at the real control. <!-- f113d2a1a -->
- **What zigame can do, in one list:** `/features`, or the help button in the status strip, has every feature with a search, what it needs, and whether this computer has that. **Show me** points at it in the window, **Try it** puts a sentence for it in the chat box. `/help` and the agent answer questions from the same list, also when something doesn't work. <!-- f113d2a1a -->
- **Tips, each once:** one line over the chat box when zigame can do more for what you are doing, such as a model from your own picture with Tripo. Settings → Appearance → **Tips** turns them off. After an update, a card names the best of what is new. <!-- f113d2a1a -->
- **Settings for what is new:** Rendering has the size the scene is drawn at, a frame rate to hold and how finely air, clouds and rain are worked out. Two new pages, Performance and Network, hold what a picture, the memory and the download may cost, and how a match sends. <!-- eed75b3ea -->
- **Every long list has a search:** a list or menu of the editor with more than ten entries has a field to type in. It knows other words for a thing ("lamp" finds Light) and doesn't mind capitals and accents. <!-- eed75b3ea bc2d1cc36 -->
- **Blender models while the agent goes on:** up to eight are made at once, and a grey box can stand where each one will be. <!-- 85dc70db8 -->
- **The agent can delete a file nothing uses** (`remove_file`), and one Undo brings it back. <!-- 85dc70db8 -->
- **Rows from a script:** Lua reads and writes the rows a component holds, such as screens, reactions and variables. <!-- 85dc70db8 -->
- **A history for a project made without Git:** **Start one** in the history, or `zigame start-history`. <!-- 65f131640 -->

#### Graphics and effects

- **Bounced light:** `bounced_light` on the `Environment` (`low`, `medium`, `high`). Sun, lamps, sky and glowing materials light a surface by way of others, so a red wall colours the white one beside it. Nothing is placed or baked: it follows what moves, opens or goes on. It is off until you turn it on: then rooms get darker, because the light they had was never there, and a frame takes some milliseconds longer. `zigame screenshot --path-traced` draws the exact picture to hold it against. <!-- e0e7c1410 0eec8997b 6d1177305 beca3fe19 04119df71 55d5f9ac0 728e7ca5e b3dd21994 c86b25a8b 3597a9438 a6f06f4cd d0b4b2c49 90a121c18 28f9bee86 3c3b2847b 82b34bf3f 3409c556b c863cd277 73063ca88 db53f0505 47baf90f3 8b2411a94 8a3d4ee59 37b09bb6e fbdbabb54 66b7f902f -->
- **Water one sees into:** `Water.clarity` gives depth, bent light, foam at the shore, wet sand and a view from below. Boats ride its waves (`Buoyancy.follow_water`), there are tides and currents, and whoever wades makes rings and splashes. `Water.shader` gives it a look or waves of your own. Water from before looks the same. <!-- a5e2f3f78 b99ab1481 3370c4364 6d1dcf3c3 e0712e709 616905188 -->
- **Fur on a mesh that scripts can change:** put `Fur` on a `MeshRenderer`, still or skinned, and hair grows on it, long or a few millimetres short. It moves with the wind, and `zigame.fur` changes its length, direction and colour while the game runs, also through a pattern from a picture. `check_creature` marks holes, loose skin and bald spots of a model. <!-- 3b75de970 358486e80 a1f049cf7 fb053345d 531acf3f8 2a300b449 f55b60ef6 4a1793034 fb02cdf43 -->
- **Light in the air and a full sky:** shafts of sun through a window, cones under lamps and mist in one place (`air` on the Environment, `FogVolume`), and a sky with dawn, dusk, moon and stars (`atmosphere_model: full`). Off until you turn them on. <!-- 320b8fc4b 055445df9 710746ec5 -->
- **Clouds and weather:** clouds that drift and throw shadows; rain, snow, fog, sandstorms and storms with thunder (`Weather`, `/weather storm --in 10`). The ground gets wet or white, a roof keeps dry what is under it, and the wind moves cloth, smoke, grass and trees. Weather is saved, replayed and the same for everybody in a match. <!-- 0e304b510 -->
- **Lamps that come on at dusk** (`NightLight`), and the events `dawn` and `dusk` for scripts and reactions. <!-- 0e304b510 -->
- **Effects: fire, smoke, magic, weather and hits.** One file holds sprites, smoke and fire that flow, beams, trails, lights, sounds, shakes and marks. Forty are ready, and `zigame effect <dir> make "a small blue campfire without smoke"` makes another. Add one with **Effect** in the add palette, or play it from a script, a reaction, an animation, a cue or a film. A browser draws them more simply. <!-- 5c6155b31 e029d7b63 -->
- **Shadows from many lamps, and under small things:** up to 64 lamps and spots throw one at once (`shadow_lights` on the Environment), and contact shadows show where things touch (`contact_shadows`; 0.3 suits a room). Both are off until you set them. <!-- c7e06e3dc -->
- **Surfaces with depth and wear:** stones that stand up from a flat mesh, grain up close and no visible repeat far off; dirt, moss, snow, water and bare edges on one object or a whole place (`SurfaceWear`); and decals that take the light (`Decal`, **Lit**). <!-- 614de45f3 -->
- **More from your own shaders:** `PostProcess.shader` draws an effect of yours over the finished picture, such as ink lines or mist. A material's shader can mirror the screen (`fn mirror`, with `PostProcess.ssr` on), so a wet street shows what stands there, and it is drawn on a `Terrain` and on both sides of a `double_sided` surface too. <!-- 7190dbeb1 94068c9c9 467c455b9 -->
- **Photos a player takes:** `zigame.photo.take()` saves a picture of the game, up to 4096 pixels a side, in the player's Pictures folder under the game's name, and `zigame.photo.open_folder()` shows it. The events `photo_ready` and `photo` tell the script when. <!-- 8e4453cc3 6e20b499f 442b4e1ed -->
- **A picture quality that fits the computer:** `rendering.resolution.quality` in `project.json` takes `standard`, `balanced`, `low`, `minimum` or `auto`. `auto` measures the graphics card and steps down only as far as the frame rate needs. Players find Auto at the end of the render scale slider. <!-- 555d7c25e 8f4e920e9 -->
- **Draw fewer pixels and get the full picture back:** `rendering.resolution` (also in Settings → Rendering) draws the scene at 0.33 to 2 times the window's sides. `temporal` rebuilds the picture from the frames before, `spatial` enlarges one, and `frame_rate` finds the size that holds that rate. Screens and text keep every pixel. A light scene can get slower by it. <!-- 4edbfe654 -->

#### Worlds

- **Thousands of copies of a model:** a `ModelScatter` draws a glTF model at every place of a file, and a rule of a `TerrainScatter` can name a model. Place copies with a click (**Place by hand**), `zigame copies` or `edit_copies`; with `solid`, bodies, rays and `NavAgent`s meet them. <!-- 467c455b9 9eec012f3 -->
- **Caves in a landscape, and rock to climb:** a voxel volume set into a height map without a seam (`cuts_terrain`), characters that climb voxel rock, and grown rocks and trees that stop a body (`solid` on a `TerrainScatter` rule). Rollback matches can dig. <!-- be9d775ff -->

#### Stories and characters

- **Films** (`Timeline`): cameras that cut, glide and keep two people in the picture, characters that act, sounds, subtitles and fades. Describe the shots in words, and `zigame timeline <dir> strip <name>` shows them side by side. <!-- 820065f4c -->
- **Conversations and quests:** answers that lead on, with a camera that cuts between the speakers (`Talk`), and steps that count what happens in the game, with a tracker on screen (`Quests`). Like films, they follow the game's theme, its languages and the player's options, and online everybody is in the same one. The example `afterimage` shows all three. <!-- 820065f4c -->
- **Characters that fall, lie there and get up:** put a `Ragdoll` on a skinned character. A body is fitted to its model, a push rocks it, an arm or a tail can hang loose, and a ray says which bone it met. Online everybody sees the same fall. <!-- 38dd02266 -->
- **Poses and borrowed moves:** turn single bones, or keep a pose and fade to it (`PosedBones`); let a tail or a tentacle of up to 24 bones reach for a place (`LimbIk`); play another model's clips (`borrow_clips`, `zigame asset <dir> borrow`). <!-- 38dd02266 -->
- **Every shape of a face:** a model keeps all the shapes (morph targets) of its file, GLB or FBX. `BlendShapes` wears up to 255 of them by name, and a script sets a whole face in one call: `zigame.animation.set_shapes(self, { Smile = 0.4, JawOpen = 0.1 })`. <!-- 4cd30330b -->
- **Characters that find their own way:** give a `NavAgent` a place, a patrol or somebody to follow. It goes round walls, up stairs and ladders, over gaps and through doors, and says when it arrived or is stuck. Nobody marks the ground: it is read from what is solid, and again after digging. Scripts ask with `zigame.nav`, and `nav_report` says why one can't get there. <!-- 2fd697db9 6ac08d044 a79ff10b5 4f5b8931c -->

#### Game screens and languages

- **Lists, grids and tables** on a game's screens (`List`): they scroll, sort and filter, and show a script's table or a data file. <!-- 9c178d557 -->
- **Fields to type in** (`TextField`): with selection and undo, Japanese, Hebrew and Arabic too, and a keyboard on the screen for a controller. <!-- 9c178d557 -->
- **More parts for screens:** tabs, sliders, drop-downs, cooldown rings, tips that compare, right-click menus, a 3D model in a panel, drag and drop with rules (`Draggable`, `DropSlot`), windows the player moves and sizes (`Window`) and movement written as data (`Motion`). A label stays whole at the picture's edge with `keep_inside`. <!-- 9c178d557 85dc70db8 -->
- **A game in several languages:** `strings.de.json` beside `strings.json`. `zigame screen <dir> check` looks at every screen in every size and language and says what to fix. <!-- 9c178d557 -->

#### Controls and accessibility

- **Controls the player can change:** every game has two ready screens, `controls` and `accessibility`, in its own theme, for keyboard, mouse, controller and touch. `{action:jump}` in any text shows the button of the device in hand. A game's actions can be taps, holds, double taps, toggles, chords and series, different on foot, at the wheel or in a menu. <!-- 5ac65f941 -->
- **Controllers in full:** rumble patterns, triggers that push back, the light, aiming by tilting, and joining during play. A game made from a template pauses when a controller is lost. <!-- 5ac65f941 -->
- **Options for more players:** larger words, colour corrections, less shake and flash, one hand, slower play, subtitles and menus read aloud. `zigame check` says what a game lacks, and `zigame colorblind <dir> <picture.png>` finds colours that look alike. <!-- 5ac65f941 -->

#### Multiplayer

- **What a player does starts at once:** a spell, a shot, a lever or a coin shows on their own screen right away, and the host confirms it or takes it back. Coins, switches and guns do it by themselves, scripts with `zigame.net.act`. <!-- 4138061e5 -->
- **Cues:** one name plays an effect, a sound and an animation once on every screen (`zigame.cue`). <!-- 4138061e5 -->
- **You say who is told:** by team, owner, room, distance or what can be seen, and how much a second. `zigame net told` shows which player hears of what. <!-- 4138061e5 -->
- **Fair hits:** with `net.fair_hits` on, the host judges every shot and blow where that player saw the others (a script's own ray or overlap with `as_seen_by`). `zigame net simulate --shots N` tries it. <!-- 4138061e5 -->
- **Rollback matches can have physics** and change levels. <!-- 4138061e5 -->
- **Players through an outside service:** a game written in Zig can host and join over a connection service of its own choice, beside UDP and WebSocket (`net.Provider`; docs/NETWORKING.md has the steps). <!-- 569575c58 -->
- **A desktop game can know its Steam player:** `zigame.steam.player()` gives a script their name and ID when the game runs in its own window with Steam, and says why when it does not; the game plays on either way. You put your App ID in `project.json` and Valve's own library with your game: zigame brings none of Valve's files. Invites and matches over Steam are not part of it (docs/NETWORKING.md has the steps). <!-- 00e9e9923 -->

#### Speed, saves and upgrades

- **Why is it slow?** `F3`, `zigame perf <dir>` or the agent's `get_perf` names what costs most, down to a script's line, and the next step. The pages **10 min**, **Memory** and **Views** show which frames stuttered, what holds the memory and where on the picture the cost is. A game can set budgets for a frame, its memory and its download. <!-- de7466421 5456c1490 7c533c74e 1f69e1fed -->
- **An upgraded game behaves as it did** until you say otherwise: `zigame behaviour <dir>`, or Settings → Project details, has a switch for each thing the newer zigame does otherwise. Your own shaders go on drawing, whatever the new version calls its functions, and a recording plays on the zigame that made it. On Linux and on a Mac, a project that stays on 1.0.0 opens in 1.0.1, the same version built for every 64-bit PC and every Mac with Apple silicon. <!-- fc750114e 4fc8e0657 4021f7dd8 5759bc017 -->
- **Players' saves stay readable:** `zigame saves <dir> keep <slot>` keeps one as a sample, and `zigame saves <dir> check` says whether it still loads whole. <!-- fc750114e -->

### Changed

- **zigame has its own licence now, the zigame License 1.0, in place of MIT.** Nothing changes for your games: zigame stays free, you may read and change it, and what you make and sell with it is yours. New is what needs our written permission: its code in another engine or in another tool for making games, its code in a game built with another engine, and selling zigame itself or offering it as an engine of your own. What was published before (up to 1.0.3 and 1.1.0-rc.3) stays under MIT. <!-- 57cfe7b4e -->

#### The editor and the agent

- **Gemini CLI needs a paid key:** Google closed it to personal accounts in June 2026. It still works with a paid Gemini API key or a company's licence, and the chat says where the key goes. The setup screen says in plain words what each agent costs today. <!-- f113d2a1a -->
- **A mistyped command line** is answered with what is wrong and how that command is written; before the whole help came after it, and the reason had scrolled away. <!-- f113d2a1a -->
- **Small windows:** most sheets are as tall as what is in them, their lists scroll, and every button and setting stays in sight, down to the smallest window. A narrow column no longer breaks a word in the middle. <!-- f113d2a1a ca093e245 65f131640 eed75b3ea bc2d1cc36 -->
- **A money limit in Turbo mode says when it can't work:** Codex and Antigravity CLI don't tell zigame what a run costs. The chat says so before the run, and what ends it instead. A policy with only `max_cost_usd` no longer turns on there: add `max_minutes`, `max_turns` or `max_tokens`. <!-- 2c9690ce6 -->
- **The delete key of a Mac** deletes the selection in the picture; before it took fn as well. <!-- f113d2a1a -->
- **The agent's tools:** `blender_stage` answers "started" at once (`"wait": true` waits for the model, as before), and the short answer of `get_perf` leaves out older warnings and cheap passes and says how many (`detail` has all). <!-- 85dc70db8 de7466421 -->
- **"Write" on your list of allowed calls** means the project's files, by where a path leads, for Gemini CLI too. <!-- 0c64b6d9f -->
- **A play test's 60 seconds** leave out the time the graphics driver takes to compile shaders. <!-- 119d9743f -->

#### Graphics and speed

- **Big scenes cost much less:** what did not change is not worked out again, what something else hides is not drawn, and characters nobody sees are not posed. It costs a little more memory for each object. <!-- 951d9ed43 -->
- **Shadows cost less:** they are drawn again only where something changed, and a sun with a soft edge (`shadow_softness`) takes a fraction of the time it did. `shadow_memory` on the Environment (128 MB by default) limits the extra memory. A small 3D game can take a little longer for each picture than with 1.1.0-rc.3. In the three games measured at 1920x1080 it was up to about 13 percent or 0.12 milliseconds on a Radeon or a GeForce, and about 4 percent or 0.45 milliseconds on an Apple M5; on a Windows PC that has only Direct3D 12 it can be about 20 percent. <!-- c7e06e3dc 8bc6d61a5 27b43fb53 8278d5a00 473688711 -->
- **Textures load what the picture needs**, within 2 GB of graphics memory (`rendering.textures.budget_mb`, Settings → Rendering), so a large level shows sooner. Compressed ones come a little closer to their picture. A picture file that gives two sizes is refused. <!-- 614de45f3 19ede9350 -->
- **Voxel ground is solid wherever something moves**, at its finest, wherever the camera looks, and is built on several threads. A new `Planet` or `TerrainVolume` is drawn as one surface where detail levels meet (`seamless`), about twice the work while the camera moves; old scenes keep theirs. <!-- be9d775ff -->
- **On a Windows PC without a Vulkan driver** (Direct3D 12) a game makes only what its first scene shows before the first picture, and the rest behind the frames. The price: something new in the first seconds can halt the picture for some seconds. The window goes on answering Windows meanwhile, and a match keeps that player for up to a minute. <!-- 51c7d67db -->

#### Multiplayer, publishing and platforms

- **Joining a match by its address:** `zigame net host` prints what the others type, and `zigame net join` refuses an address without its port and says which one it is; before it failed and did not say why. <!-- f113d2a1a -->
- **zigame's Windows downloads are signed**, the programs and the installer, by Lightning Studio LLC. A game you package carries no signature of ours; yours works as before. <!-- 0bcef9537 -->
- **The publish sheet explains what Windows does with a game nobody signed:** it warns anew at every new version, and a Windows 11 PC with Smart App Control on refuses it, while a signed one runs. A browser that cannot run a web game names the ones that can. <!-- f113d2a1a -->

#### A game made with 1.0, after you upgrade it

These changes have no switch. `zigame upgrade <dir> --try` plays a copy of your game first and shows you the
pictures that changed:

- **Online, everybody needs the new version:** a copy built with 1.0, or with a release candidate of 1.1, and one built with 1.1 refuse each other, and the 1.1 copy says who has to update. <!-- 4138061e5 -->
- **A published game that updates itself:** a copy built with 1.0.0 or 1.0.1 plays the first start after the update with its old engine. When the new version uses something that engine does not know, that start says "cannot start: its first scene could not be read", and the next one plays.
- **A build leaves more files out:** private keys, sign-in files and older builds of the game. It names each one; if your game needs one, name it under `publish.include` in `project.json`. <!-- 6b840ba4f -->
- **A game with an orthographic camera looks a little different:** shiny ground is lit evenly from edge to edge, highlights moved to where they belong, and fog no longer lies in rings. <!-- 0e8d35188 59780d16d -->
- **Shadows that were missing are there:** the sun's from things far out of view, a spot light's from a thing just out of view, and the outline and morph of a thing just past the picture's edge. A single point on a shadow's edge can differ too. <!-- 951d9ed43 c7e06e3dc -->
- **A crowd's far figures have other shadows,** where it has an `impostor_distance` or a `lod_distance`: each throws its own outline, where a rectangle several times as large lay on the ground, and the far figures are as light as the ones near by. So the ground under a crowd is lighter. A crowd of more than 50,000 drawn units keeps rectangles, now as large as its figures. <!-- 0e5c4801e -->
- **Corners far away look a little lighter:** `PostProcess.ssao` fades out in the distance, where it covered hills with dark specks and lines. <!-- 8bc790638 -->
- **Faces from a few models change:** where a model's file gives no positions for a shape (morph target, shape key), 1.0 left that shape out, and each one after it answered to the name of the one before: a smile could close an eye. Every shape answers to its own name now; if your game worked around it, use the right one. Models exported from Blender are not affected. <!-- 4cd30330b -->
- **Voxel ground:** on a `Planet` or a `TerrainVolume`, what falls lands elsewhere than before, and a 1.0 recording over such ground does not play back. On a client of an online match `zigame.planet.dig` answers 0, and the hole comes a moment later. <!-- be9d775ff e78e68e9c -->
- **Very full piles stand.** With more than about four thousand pairs of bodies touching at once, things used to fall through the floor. <!-- 38dd02266 -->
- **`zigame check` may find tests of yours that fail.** 1.0 counted a play test that asks about a picture (`t.expect_pixels`, `t.expect_golden`) as passed without looking at it. Now `check` looks where there is a graphics card, and where there is none such a test counts as skipped. `zigame check <dir> --no-pictures` leaves the pictures out. <!-- b6f13f34a -->
- **In a Zig game or native code,** a component pointer kept from one frame to the next and written through changes nothing on screen: ask for the component again each frame. A shader of your own that reads `sun_shadow_map` itself keeps the slower way of drawing shadows. <!-- 951d9ed43 c7e06e3dc -->

Every other change that a game would notice has a switch, and your game keeps the old way until you turn it
on, in Settings → Project details or with `zigame behaviour <dir> on <name>`. A new project has them all on.

- **Light and shadow:** `shadows_meet_casters` (a shadow begins at the foot of what throws it, no sun comes through thin walls, and a soft sun's edge is as wide as that sun makes it), `glass_lets_light_in` (clear glass throws no shadow), `shaders_on_every_surface` (your own shader is drawn on a `Terrain` and on the backs of `double_sided` surfaces). <!-- c33234e01 878abc6b0 467c455b9 -->
- **Solid things and cloth:** `thin_boxes_are_solid` (a door, a shelf or a tile thinner than 10 cm stops what meets it in 3D; it had no body), `cloth_settles` (clothes over each other stay on in a fast turn and come to rest), `overlaps_find_all` (`overlap_sphere` and `overlap_box` look further than the first 256 bodies). <!-- 29f148c52 2baeb3bbd 38dd02266 -->
- **Mouse, time and sound:** `even_mouse_look` (the mouse turns the view as far on every screen), `slow_motion_in_window` (`zigame.time.set_scale` slows the game's own window too), `sounds_end_once` (a `Music` with looping off is played once). <!-- 45c59fb10 5ac65f941 bc2d1cc36 -->
- **Characters:** `plant_every_leg` (`FootIk` on mirrored legs), `wear_every_shape` (a clip, the model's own file and `Morph` reach the shapes past the 64th), `animations_play_effects` (an animation event `effect:<name>` plays it). <!-- 38dd02266 4cd30330b 5c6155b31 -->
- **Scripts:** `hear_script_variables` (reactions and `zigame.on` hear what a script writes), `day_events` (`dawn` and `dusk` are sent). <!-- 5963ca776 0e304b510 -->
- **Screens:** `screens_draw_as_written` (pictures fill their box, a theme keeps all its styles, Hebrew and Arabic read from right to left), `speak_translations` (a player who chose no language reads their computer's, if the game has it). <!-- 9c178d557 -->
- **Online:** `online_menus` (menus answer while a match waits, was refused or is over), `host_runs_every_scene` (later scenes run at the host alone, so call `zigame.net.leave()` before you load your menu), `clients_act_at_once` (shots, switches and coins answer at once), `screens_leave_matches_alone` (a button changes no value of the game in lockstep or rollback). <!-- fc750114e 4138061e5 9c178d557 -->
- **Saves:** `strict_save_keys` (a saved entity goes back only onto one with the same `Persist` key), `keep_new_variables` (an old save keeps the variables the game has gained since), `saves_follow_origin` (in a very large world a save comes back where it was made). <!-- fc750114e 45c59fb10 -->
- **Very large worlds and ground:** `scenes_follow_origin`, `sky_follows_origin`, `spin_follows_origin` (scenes, the sky and spinning things stay right when the world's centre moves), `ground_made_anew` (ground whose seed or size a script changes is new at once), `rules_grow_models` (a growth rule that names a 3D model grows it). <!-- 45c59fb10 e78e68e9c 467c455b9 -->

### Fixed

What would change a finished game has a switch and stands in the list above.

#### The editor and the agent

- Rolling back, switching to a fork, Undo and Discard lose no file that no checkpoint holds, and updating a package keeps what you added in its folder. Such files are put aside, and `/history` shows them and brings them back. <!-- 6f7ffb55a -->
- In the editor, a checkpoint waits two minutes at most for git, which may be asking for a signing password or running a hook; before it could wait for ever. <!-- 6b840ba4f -->
- A message that was not sent, because there is no agent yet or it stopped, stays in the chat box, and the chat says why. <!-- f113d2a1a -->
- zigames open at once keep each other's settings, recent projects and trust. <!-- 65f131640 d40902179 -->
- The editor and a match's host close at once. On Windows, a program that says too much, an agent that hangs when asked for its version or a Blender export that hangs no longer holds zigame up. <!-- 65f131640 5759bc017 -->
- **Stop** ends what an agent was only just starting, on a Mac too. <!-- 244d0dd51 -->
- The agent is no longer told to fix an error that was logged before its chat was open. <!-- 951d9ed43 -->
- A `run_lua` that fails halfway leaves nothing behind, in a running game too, and what a project's own tool changes is always saved. <!-- 85dc70db8 4b6205bbd -->
- A `project.json` that was broken counts again as soon as it is mended. A page of Settings writes only what you changed on it, and giving an action another key keeps what somebody wrote into it by hand. <!-- eed75b3ea bc2d1cc36 -->
- The line you type in under the log stays at its foot; before, it and Watch were gone once the log had seven lines. <!-- ca093e245 -->
- A warning under a reaction is shown whole, and a level's reaction that writes a variable of the start scene is no longer called wrong. <!-- e029d7b63 -->
- A long search after `/input`, `/assets` or `/history` no longer stops the editor when its field ends inside a letter, such as é. <!-- f113d2a1a -->
- When zigame crashes on a Mac, the report names what called the function it happened in. <!-- dad747c7c -->

#### Games, saves and screens

- A game that could not be loaded again is not saved: the script hears `false` and why, and the save before stays. A full disk or a crash while saving leaves the old save too, and a save that is refused leaves the world as it was. <!-- 83fcc3623 45c59fb10 -->
- After **Stop**, no pause menu stays over the picture, and Play runs. <!-- 45c59fb10 -->
- A clip that plays backwards, or has looped for over an hour, is right online and after a load. <!-- 45c59fb10 -->
- On a slow computer the mouse no longer loses part of a turn. <!-- 45c59fb10 -->
- A script can set the fields that another script's file declares. <!-- 45c59fb10 -->
- Words that wrap beside something in a row keep their last line. <!-- 820065f4c -->
- A run stopped with Ctrl+C keeps its list of events. <!-- 5963ca776 -->
- A picture over 8,192 pixels on a side is shown, smaller; a file nested thousands deep is refused in words; a body whose scale is no number is left out instead of ending the game. <!-- 45c59fb10 -->

#### Graphics and ground

- When the graphics card has no memory left for a part of a picture, zigame goes on and draws it in the next frame; 1.0 ended. A screenshot, a film or a player's photo is taken again, or is an error that says what to do, never a black picture. <!-- e13c10b37 -->
- Where zigame draws with Vulkan, as it does on Windows and Linux whenever the graphics driver has it, it no longer ends when the graphics card answers late because something else keeps it busy, and neither do the games made with it. The picture stands still until the card answers, and the window can still be closed. A game packaged with an earlier version has the same fault: build it again. <!-- 289e5fc86 -->
- Several digs in a row no longer load the scene again, stop Play and lose unsaved work. <!-- be9d775ff -->
- Before Play and in a screenshot, a crowd on hills stands on the ground, not inside it. <!-- 80dd449de -->
- A crowd that a script takes away and makes again is drawn, a morphing mesh keeps its painted colours and outline, and a mesh that two skins wear is whole on both. <!-- e78e68e9c 4cd30330b -->
- A model file of a few hundred bytes can no longer keep zigame busy for hours. <!-- 4cd30330b -->
- For games written in Zig: a `VolumetricChunkManager` with a full queue leaves no hole in its landscape. <!-- fd5307925 -->

#### Multiplayer

- On a client, a character whose clip walks it (`root_motion`) stays over its place; it ran ahead and jumped back each round. <!-- b60a52c77 -->
- A script's dig no longer ends an online match, and holes in a second planet or cave reach the other players, also after the level starts again. <!-- 85dc70db8 e78e68e9c -->
- In a rollback match, a sound that a wrong guess stopped, paused or turned down is heard again, and one that begins right after `stop_all` or with the next level is not cut off. <!-- ee0b82216 -->

#### Publishing and platforms

- A signed Mac game loads its own native code: `zigame build` signs the libraries in the app and gives it the permission to load them. <!-- 5db642e1b -->
- zigame installed where you may not write builds games. A build that stops halfway leaves nothing behind, and a finished folder stays when signing or publishing fails after it. <!-- 45c59fb10 -->
- A game closed during a download fetches its update at the next start, an update that can't finish leaves a whole game and all of the player's files, and double-clicking a game twice starts it. The first update of a game made with an older zigame still follows the old rules. <!-- 65f131640 -->
- A web game with a mistake in a shader of its own is no longer a black page: that material is magenta, and the console names the file and line. A shader saved with a byte order mark compiles. <!-- e78e68e9c -->
- On a first visit a web game no longer stops for a moment right after its first picture. "Loading…" stays a second or two longer instead, until the pictures are ready, and the game runs evenly from its first step; keys you press meanwhile count. <!-- 66846370b -->

### Security

- **Keys stay out of your builds and your history:** a build leaves out `.env` files under other names, private keys and older builds that may hold one. No checkpoint takes a new `.env` along, Discard and Undo never write over one, and a new history leaves the coding agents' settings out. A history made before may hold a key: `zigame check` finds a `.env` or your update key there while that file is still in the project's folder, but no deleted file and no other key. Replace a key that others could read there, such as one in a `.env`. Don't replace the update key: the copies players have take no update signed with another, so keep a history that holds it to yourself. <!-- 65f131640 0c64b6d9f 6b840ba4f -->
- **A project's own words can't slip into a command:** names, paths and versions from a project's files stay one quoted word in a command that zigame suggests, in every common shell. Names with spaces work there too. <!-- 4b7d86dee -->

## [1.1.0-rc.3] - 2026-12-22

The editor again: settings you can find, a picture of every checkpoint, a Record that ends with a
video, a chat that holds still, and a window that closes at once.

### Added

#### The editor and the agent

- **A settings page:** a gear in the title bar (`Ctrl+,`) opens pages with a search, in place of one long list. What is behind a sheet is blurred. <!-- e8a5be4 -->
- **The agent's button:** the button under the chat names the model at work ("Opus 5.6"), holds **Plan first**, and is red while permission prompts are skipped, in place of a banner that stayed. <!-- e8a5be4 -->
- **Pictures of checkpoints:** each checkpoint shows what the scene looked like. <!-- e8a5be4 -->
- **Record ends with a video:** press it again and a card shows the recording and its video, kept in `.zigame/videos/` (MP4 when ffmpeg is installed, else AVI). <!-- e8a5be4 -->
- **An agent plays and looks in one call:** `play_look` (also `zigame play-look` and `/play_look`) takes a list of moments, each some input, a wait, then pictures and values; it took a call for every step before. <!-- 00ab206 -->
- **Parts of a game side by side:** once you like the look, the agent is told to build the layout, scenery, sound and screens at the same time. <!-- 00ab206 -->

### Changed

#### The editor and the agent

- **Closing** the window takes a moment where it took up to six seconds: an unsaved edit is saved, and zigame asks only when a save fails. <!-- e8a5be4 -->
- **Pictures** in an answer sit side by side. <!-- e8a5be4 -->

### Fixed

- The Linux downloads start on any 64-bit PC: they were built for a CPU with AVX-512 and stopped with "illegal instruction" on one without it. A Linux game packaged with 1.0.0 or 1.1.0-rc.2 has the same fault: build it again. <!-- e41a789 -->
- The scrollbar in your hand and the text you read stay where they are while an answer comes in. <!-- e8a5be4 -->
- The buttons of a second approval are in view when it comes after you answered the first with Enter. <!-- 5cc21fe -->

## [1.1.0-rc.2] - 2026-12-21

The same as 1.1.0-rc.1, plus a way to follow the betas and release candidates.

### Added

#### Versions and updates

- **Update channel:** Settings → "Offer betas and release candidates" (or `zigame update channel pre-release`, `set_update_channel` for the agent) offers each beta and release candidate as an update; off, zigame only offers full releases, as before. <!-- 9652779 -->

## [1.1.0-rc.1] - 2026-12-21

1.1 only adds: everything 1.0.0 offered is still there, and a project made with 1.0.0 keeps
running on zigame 1.0.0 until you upgrade it.

### Added

#### Animation

- **Layers:** up to eight clips or blend trees at once on one character, each with its weight, its bones and a fade, so it can walk while its arms swing a sword. <!-- 8accd27 -->
- **State machines:** states, parameters, transitions with cross-fades, and events, kept in an `assets/animations/<name>.states.json` file. <!-- 28abccc -->
- **The state graph:** a state machine drawn as boxes and arrows, lit as the game plays: the current state, a cross-fade along its arrow, the live parameters and the last events. <!-- ecfbcbf3 -->
- **Limb IK:** hands and feet reach and hold any surface, a wall, an overhang or a ledge; the body follows and the head looks. <!-- 584095f -->

#### Worlds

- **Landscapes from height maps:** a 16-bit PNG, raw or tiled height map up to 8193 × 8193, drawn in tiles with detail levels and solid everywhere; `zigame.terrain.height` and `normal` in Lua. <!-- 935c8b8 -->
- **Ground materials and growth:** up to eight ground materials by mask, slope and height, grass, rocks and trees scattered by rule and seed, and cliffs that rise without jagged steps. <!-- a04f3ff -->
- **Spawners:** a seeded burst of varied copies in a layout, never saved, that become ordinary entities when you unpack them. <!-- 358cbb4 -->

#### Versions and updates

- **A project keeps its zigame version:** a newer zigame starts the version `project.json` names, kept side by side and downloaded only when you ask. <!-- 4a6339f -->
- **`zigame upgrade`:** moves a project to a newer zigame on a copy first, reports what changed (tests, replays, pictures, frame time, memory), and one Undo takes it back; `/upgrade` in the editor, `upgrade_project` for the agent. <!-- 62a814b -->
- **1.0 games keep working:** what 1.0.0 offered is frozen, and games made with 1.0.0 must still replay, check and save the same on every later 1.x. <!-- 7a892ab -->
- **zigame updates itself:** download progress with Cancel, and a small updater window during the install that offers to go back. <!-- 358cbb4 44af11d -->

#### The editor and the agent

- **Motion:** sheets, menus, the drawer and the chat move instead of jumping, and Settings → **Reduced motion** stills them; the first screen fits a small window. <!-- afe6a24 -->
- **Codex in the chat:** replies stream in, every step is a row, sub-agents are cards, and Stop never freezes the editor. <!-- ad30fab -->
- **Many entities at once:** `get_entities` and `edit_entities` read or edit many entities in one call, all or nothing, as a tool, a command and `/` rows. <!-- 358cbb4 -->

### Fixed

- An HDRI sky, a GPU error or a lost graphics device no longer ends the editor. <!-- 358cbb4 a42f1a6 -->
- Lit materials build on Direct3D 12, so a Windows machine without Vulkan runs zigame again. <!-- f66714a -->
- A Codex turn starts on Windows in every mode: its command line fits cmd.exe's limit and no longer grows with each tool it approves. <!-- b3ad07c c844cea -->
- A wheel or click on a popover over the game's picture stays with the popover. <!-- d95faaf -->
- The edit trail credits each file to the right side, you or the agent. <!-- 5d0b370 -->
- A save made after a load reads back the same: a load matches a saved entity only by its own key. <!-- 8b7aa56 -->
- An entity at a far id costs memory for its own page, not for every id below it. <!-- 7689e6a -->

## [1.0.3] - 2026-12-25

### Security

- **Keys stay out of your game:** a build took a `.env` in the project's folder along, and the folders of the coding agents at its top: `.codex/`, `.gemini/`, `.agents/`, `.agent/`, `_agents/`, `_agent/` and `.antigravity/`. Whoever has the game could read what stands in them. They stay behind now, in the folder, the one file and the browser's `game.tar` alike (`.env.example` and its like still go along).
- **If you handed out a game built with 1.0.0 to 1.0.2** and its project held one of these: replace the keys in it, build again and take every old download down, an update's file too.
- **If your game itself needs a `.env`, or a folder of its own called `_agents/` or `_agent/`**, give it another name; the build names each that it left out.
- **If GitHub builds your game** (`.github/workflows/zigame-publish.yml`), it goes on with the zigame that wrote that file, and takes along what is committed: take these files out of the repository.
- **If you build into a folder inside the project** other than `dist/` (`--out`), delete the old builds there first: the next build takes them along.

## [1.0.2] - 2026-12-23

### Fixed

- **"Delete unused" keeps the files your game uses:** `/assets` → Delete unused, and `zigame asset rm`, called a file unused when only a screen, a theme, a moveset, a state graph, a table in `data/`, a package or native code named it, or when a script puts its name together from parts, and deleted it. A file stays now when its name is anywhere in the project's files, when a script can put its name together, and when it is a Blender file, or the licence or README of files that are there. A name that is made in a way zigame can't follow is still called unused, so look through the list before you delete.
- **"Delete unused" saves a version first:** it saved one only afterwards, so a file that was in no version yet was gone for good. Undo brings the files back now, and a file that no version holds, because `.gitignore` leaves it out, stays where it is. What 1.0.0 or 1.0.1 deleted is in the project's history when a version was saved while the file was there.
- **A game that is a folder takes its updates:** one built with `--update` and without `--single-file` refused every new version, because of the licences beside it. If your players have the game as one file, go on building with `--single-file`: a copy made with 1.0.0 or 1.0.1 takes a folder too, and its `game/` replaces anything else of that name beside the copy.
- **An update may take as long as it needs to download:** a game gave up after three seconds, however large the file was. It gives up now when nothing comes for 30 seconds, and has to stay open until the download is done. Copies of a game that you built with 1.0.0 or 1.0.1 still have the three seconds, for their next version too.
- **An update that is stopped half-way is finished at the next start:** on Windows, a game that is a folder and was started a second time during its update got the new launcher and kept the old game. And a version that can't be put in place yet is no longer downloaded again at every start.
- **The start that puts an update in place plays the new version with its own engine:** the old engine went on until the start after it. In copies of a game that you built with 1.0.0 or 1.0.1 it still does, for their next version.
- **A Mac app no longer tries to update itself:** one made with `--mac-app` and `--update` would now have put the new version into the app, which ends its signature. A new version of an app is a new download, as `/publish` always made it. An app made with 1.0.0 or 1.0.1 still puts your next version into itself.
- **`zigame.require` takes the longest name it allows:** a module's name of 117 to 120 letters wrote past the end of a buffer.
- **A model reads only files in its own folder:** a file name encoded twice (`%252e%252e/x`) passed the check and opened a file one folder up.

## [1.0.1] - 2026-12-22

### Fixed

- **zigame and the games it packages start on any 64-bit Linux PC:** the 1.0.0 Linux downloads were built for a CPU with AVX-512 and stopped at once with "illegal instruction" on the many PCs without it. A Linux game packaged with 1.0.0 has the same fault: build it again with 1.0.1. The 1.0.0 Mac download was built for an M5 and stopped the same way on every older Mac, and so does a Mac game packaged with it. Windows and browser builds never had it.
- **zigame no longer closes on a Windows PC whose graphics driver has no Vulkan:** there it draws with Direct3D 12, whose compiler refused a shader, and the first 3D scene ended the program. Nothing looks different.

## [1.0.0] - 2026-12-15

zigame is a game engine and editor written in Zig, made for building games with an AI coding
agent. The editor is two panes, a chat that hosts the agent you already use (Claude Code
or Codex) beside the live game, over a project that stays plain files: JSON scenes, Lua
scripts, your assets, and git underneath. Every capability is one operation behind a click,
a `zigame` command and an MCP tool, so the agent makes, plays, tests and checks a game
with the same tools you use. The editor runs on Windows, Linux and macOS (Apple silicon);
a game ships as a desktop build for each of them, or as a web page that plays in a browser
with WebGPU. zigame is MIT-licensed.

1.0.0 is the first public release, and the development history before it is not public. There
is no earlier release, so nothing below is a change: each line is something 1.0 does, grouped
by area.

### Added

#### The editor

- **Two panes:** the chat and the live game in one framed window, with a measured type scale, the design system's accent, every edge on a physical pixel, and an F1 sheet listing every shortcut with the engine's version in its header.
- **Scene tree:** filter, expand, lock, drag to reorder or reparent, duplicate and delete; tags and collision layers shown as coloured chips; the `+` palette says where it adds, and the tree follows the selection.
- **Direct manipulation:** click, Shift/Ctrl-click or box-select in the picture; move, rotate and scale gizmos in world space; snapping steps; orbit and frame; drop onto the surface below; saved camera views on Ctrl+1 to 9.
- **Inspect drawer:** a measured property grid for every component field (rotation in degrees), several entities edited at once, Reactions as rows, and an edge you drag to give it its share of the picture.
- **History:** every edit, yours or the agent's, is a checkpoint; a strip of thumbnails, each saying what changed in words; `/history` compares, rolls back after showing its plan, names a fork and switches lines; Undo walks the whole stack. Git does the storing.
- **Play in the picture:** Play, Stop, Step, speed, pause on error, play from here (Ctrl+F5), restart from the last checkpoint, Record and snapshots; edits made while playing wait on a Keep card.
- **Input goes to the game you play:** a playing game keeps the keyboard, the mouse buttons and the controllers wherever the pointer is, and a game that locks the mouse gets it on a click; Esc lets it go.
- **Scene switcher:** the tool bar starts with the scenes of the project, and a narrow bar folds its least-used buttons into a menu.
- **The agent hears your edits:** what you change in the editor while the agent works (a moved entity, a field, a saved file) is told to it on its next call, and `edit_trail` lists it all.
- **Copies of the project for parallel work:** `lane_new` makes a copy of the project in its own git branch inside `.claude/worktrees/`, served by its own headless `zigame worker`; every zigame tool takes `lane` to work in that copy. `zigame lanes` lists, stops and removes them. `merge_lane` brings a copy's work back as one commit you can undo: scenes merge entity by entity, and a field both sides changed is a choice, never conflict markers. A removed copy is kept as a branch, up to a limit you set in Settings > General > Lanes (20 by default), and can be uploaded to the project's git remote. With Claude Code, each subagent the agent starts gets its own copy by itself, and shows in the one chat as a folded group under the call that started it. While copies exist, the right pane shows a live view of each beside the main one (focus, maximise, its own camera, a menu to play, compare, merge or stop it), and Play has a dropdown to pick which copy opens in its own window. You can edit inside a copy's view too: select, change fields, drag the handles, undo; the agent working there is told what you changed. Merging a copy back runs in the background; its sheet lets you tick which files or objects to take and settle a conflict by picking either side, and History shows each merge as its own kind with Undo. Under Codex, the agent starts a separate Codex session per copy, each able to change only its own copy (checked on the real Codex CLI); in Turbo mode they are held to its time and token limits, and when one finishes the main agent picks up its result by itself. Even in an Explain or plan turn the agent may try things in copies; the main project stays untouched. A change you make to the open scene while a copy merges back is kept.
- **Turbo mode:** `/turbo` (or `--turbo <policy>`) lets the agent work with no one at the keyboard under a policy you write once: anything it doesn't name is refused, publishing, signing, paid generation and outside network never pass, the agent decides questions itself and writes down why, and every answer is logged; time and money limits end the run. Its switch is in Settings > Permissions, beside each policy's rules.
- **Console and errors:** a console in the log drawer; an error opens the script on the failing line, and Explain asks the agent about it in a read-only turn; the error count starts fresh with each Play.
- **Keyboard and access:** the whole shell works by keyboard alone and the main shortcuts from anywhere; an interface size setting, a high-contrast theme and a contrast audit.
- **Stays light:** an idle editor frame does almost nothing, and the chat and the property panel lay out only what is in view.
- **Secrets stay secret:** a password field, such as the Tripo key in Settings, never puts its real text on the clipboard.
- **Moves between screens:** dragging the window to a display with another scale keeps the editor filling it.
- **A newer zigame, if you want to know:** the first launch asks once whether to check GitHub for a newer version once a day (off unless you say yes); Settings → General → Privacy has the switch, Check for updates and Release notes, and `zigame update check` asks from a terminal. A newer version shows a line with Download; nothing installs itself.

#### The agent

- **Your agent, hosted:** Claude Code or Codex runs in the chat pane (Gemini CLI is offered too, marked untested: no turn has run on a real Google account yet); choose the agent, its model and how hard it thinks from one picker, see what each turn cost, run a plan turn first, restart without losing the conversation, and choose when it compacts.
- **A first look in minutes:** a first idea becomes a playable game from the engine's own pieces, with no downloads and no shell, then one card asks what comes next: the full art pass, more gameplay, or your own direction.
- **Approvals you can judge:** a card shows the whole request, every line, with newlines, long padding and invisible characters written out, and scrolls when it is long; it names the address a fetch reaches and what a shell command is for, and Always allow answers every open card it covers. Previewing a merge never asks; the merge itself does. An outside agent driving the editor cannot approve a card it has not read whole.
- **Project edits never ask:** engine tools that only change the project, which the turn's checkpoint can undo, run without a card; shell commands, downloads, spending, the network and publishing still ask.
- **Signing in again:** the editor asks the agent's CLI whether it is signed in each time it starts it, so a signed-out CLI shows Sign in before you type; `/login` or Settings → General → Agent → Sign in again… signs in at any time, and an expired login offers Sign in, not a paid retry.
- **A setup card that says what it needs:** it names Claude Code and Codex and says each needs an account whose plan or credits the agent's work uses.
- **Your edits stay yours:** what you change by hand is saved as its own checkpoint before the agent's turn, so undoing a turn never undoes it, and opening a project never rewrites its committed files.
- **The chat is still there when you reopen a project:** messages, replies, tool calls, pictures and checkpoints come back where you left them, with any of the three agents, kept in the project's own git-ignored folder; `/clear` empties it.
- **Chat cards:** tool calls, a collapsed thinking card, a plan checklist updated in place, pictures the agent saw, file paths that open in a sheet, and a question card (`ask_person`) where you pick from options or answer in your own words.
- **Trust first:** a folder you open runs none of its own code, scripts or tools until you trust it, and the command line asks the same; "Always allow" is remembered per tool, user and project.
- **A permissions page:** Settings → General → Permissions… lists what is always allowed and always denied, for this project or every project, with Add and Remove (also `zigame permissions` and `/permissions`); a deny wins over an allow.
- **Skip every prompt, if you choose:** a switch marked dangerous, per project and for trusted projects only, lets the agent work without asking, behind a confirmation that names what runs, with a danger line over the chat while it is on; `--dangerously-skip-permissions` does the same for one editor run. Explain and plan turns stay read-only, and no agent can read or change these settings.
- **Agents ask the engine:** `how_to` (also `zigame how-to` and `/how_to`) answers "make a door open when the player is near" in a few lines with the component, the script function or the tool, and a real example from a bundled game where there is one; it says so when the engine has no such feature. It searches the engine's own reference and the project, offline.
- **The first hour:** install and sign in to the agent's CLI from a setup card (with a code field when no browser opens), a four-tooltip tour, example prompts for each template, and example projects to open as a copy.
- **A project teaches its agent:** a generated guide (`AGENTS.md`, `.claude/CLAUDE.md`) with a recipe per feature, stamped so `zigame check` can tell when it is stale, and recipes that take the agent from a description to a real game: ask you first, pick a look, bring in a kit, build in passes, checkpoint, playtest. The docs a project's agent needs are inside every project, so it never searches outside it.
- **One operation, every door:** every operation is a click, a `zigame` command, an MCP tool and a `/` command with completion, so small edits never spend an agent turn; the MCP server answers briefly by default, describes any component on request (`get_schema`, a short line a field unless asked for more), and serves calls side by side so one stuck call never holds up the rest.

#### Projects, scenes and scripting

- **Scenes:** several scenes in one world, loaded additively, with a persistent start scene, per-file saves and fades; `/scenes` opens, loads, renames and duplicates them; scene files keep their order and every number survives a save.
- **Prefabs:** make, place, apply and revert; an instance saves only its overrides; drag one onto the picture; `place` puts many entities and instances into a scene in one call and one checkpoint.
- **Behaviours without code:** variables, reactions (when this, do that), and ready-made components for the behaviours a game is made of, such as a player controller, an aim, spawners and health.
- **Lua 5.4:** scripts run sandboxed within a budget; `zigame.*` reaches physics, joints and vehicles, audio, screens, saves, time, networking, crowds, planets and grid pathfinding; `run_lua` lets the agent change the running game. `entity:set_position` and `zigame.world.set_many` move one thing or a whole list without building tables (10,000 sprites moved with one `set_many` a step take under a quarter of the CPU instructions a frame that one `set` each took), and the budget is counted inside Lua's own loop by a small patch zigame builds Lua with, the same exact count everywhere.
- **Native code:** a project's `src/` is built with Zig into a library the engine loads like its own components (`build_native`, `/native`); a packaged game carries the library and needs no compiler, and the project's browser build links the same code; an untrusted project builds, publishes and loads none.
- **Saved games:** save slots with Continue, load and delete, and saves that survive an update.
- **Packages:** shared behaviours by git URL and hash, the templates' own behaviours as packages, and project tools.
- **Hand edits apply live:** change `project.json`, `strings.json`, a screen, a scene or an asset in any editor and the running game and editor pick it up.
- **`zigame check`:** validates a whole project and names the line to fix, inside a prefab instance too, and warns about a key a fighter's moves file doesn't know (with the nearest real one), a fighter nothing can move, and a style the theme lacks.

#### Rendering and animation

- **Lighting and shadows:** PBR materials with mipmaps, alpha cut-out and UV transforms; shadows from the sun (two to four cascades), spot and point lights, with soft contact-hardening edges; big tile maps stream only the chunks the camera sees.
- **Surface layers:** clear coat, sheen, glass that bends, blurs and tints what is behind it, brushed metal, thin films, coloured highlights and leaves lit from behind, as `Material` fields or straight from a glTF. A surface without them costs nothing extra, and the inspector keeps them folded under headings until one is used.
- **Environment:** Noon, Sunset and Night to start from, an atmosphere sky with day and night, HDR skies with image-based lighting (drop a `.hdr` on the picture), and fog.
- **Post-processing:** temporal anti-aliasing, FXAA, ambient occlusion, depth of field, motion blur, and screen-space reflections (off by default) that fall back to the reflection probe or the sky where the screen has no answer.
- **Stylized looks:** toon shading, outlines, face shading, hit flash, stepped animation, colour grading from `.cube` files and custom WGSL materials.
- **Art styles:** eight named looks; `/style` shows each as a rendered swatch, and `set_art_style` dresses the whole game in one as a single checkpoint.
- **Animation:** cross-fades, 1D and 2D blend trees, root motion, foot IK on uneven ground, up to 64 morph targets a primitive, bone attachments, and poses shared across skins.
- **Particles:** mesh particles, ribbons and trails, sub-emitters, collision with the ground or the physics world, spin, sorting across emitters, and simulation on the GPU.
- **Cameras:** smooth motion drawn between simulation steps; a follow camera that pulls in against walls and fades whatever stands between it and its target.
- **Capture:** a full-resolution still, or a replay as an image sequence (a video with ffmpeg), and a photo mode.
- **Many sprites at 60 fps:** 100,000 sprites moved by a native system, or 10,000 moved by Lua, hold 60 fps at 1280×720 on our test machine; a game that cannot keep up drops steps instead of falling further behind.

#### Physics, audio and input

- **Physics:** Jolt in 3D and Box2D in 2D behind the same components, with continuous collision, casts and overlaps, joints (fixed, ball, hinge, slider, distance, cone), floating bodies in water, vehicles (cars with two to eight wheels, motorcycles that lean, tracked vehicles that turn on the spot; a side view of each in 2D), and a character controller that crouches and rides moving platforms.
- **The physics kit:** active ragdolls (`make_ragdoll`), grabbing, destruction, ropes and impact sounds.
- **Cloth:** real-time cloth that never passes through the body, itself or the garment under it, and follows animated limbs between frames.
- **Audio:** named mix buses with live meters, music, Doppler, reverb rooms, sound muffled by walls; headless runs and tests never open a sound device.
- **Sounds made in the engine:** a synthesiser with 18 sound-effect presets and a composer for loops in key and in time (`make_sound`, `make_music`), and a sound designer (`/sounds`).
- **Input:** an input map with gamepads and rumble, player slots for local and online play, each controller its own player when a game says how many people play here (`input.local_players`), and `/input` to see each controller, whose it is, and test its rumble. A project declares as many actions as it needs, and all of them play online (up to 2,048 buttons and 256 axes a player).
- **One keyboard, two fighters:** a fighting game can split the keyboard into a left and a right hand that each take a seat on the join screen; only confirm buttons join, and Back with nobody seated returns to the game.
- **Local play is a click:** the input sheet's Local play card turns the join screen on or off, splits the keyboard into hands, names them and chooses which buttons join.
- **People pick their seats:** a game for two or more players on one machine opens on a join screen in the game's own look, where each person presses a button on their controller (or a key) to take the next seat; Start plays from one seat, the keys are the game's to rebind, a game can turn the screen off, and a replay seats the same people with no controllers attached.
- **Two pads, two fighters:** each controller drives its own player's fighter, and player 1's pad never moves fighter 2; one keyboard can still drive both when nobody holds a controller.
- **The fighting kit:** motion inputs, frame data, an exact integer match, training mode with live frame advantage, a fight camera, a hitbox overlay, projectiles, dashes and counter-hits. The project guide teaches the agent to make a fighting game: the moves file, a CPU opponent and the fight helpers.

#### Game screens and HUD

- **Display fonts:** ten open-licence display fonts ship with zigame (neon, pixel, heavy, condensed, friendly, sci-fi, handwritten, fantasy, horror, stencil); naming one in a theme or style copies it into the project with its licence, and `zigame check` names a font the project lacks.
- **Screens:** widgets, a theme and a strings table you edit in place (drag, resize, anchor); menus walked by d-pad, stick or arrows; pause, save slots, a level order with progress kept, level select, options and credits, each button a reaction.
- **Styles and glow:** a theme names looks (font, size, colour, outline, shadow, glow, a picture or nine-slice frame) that any text, button or panel takes by name, so one entry restyles every screen, the engine's join screen included; neon glow on words and frames, natively and in the browser.
- **Menus that move while paused:** a pause or options menu's own script keeps running behind a screen that stops the game, and every script still hears events during the pause.
- **HUD:** labels with weight, outline and shadow, in any font you import.

#### Assets and art

- **Import:** drop a file on the picture or use `/assets`; the kind is read from the content, each file is copied once, and big files load in the background behind placeholders; pictures are PNG or JPEG; glTF with skins, morphs, sparse accessors, texture transforms, quantized meshes, occlusion maps, second UV sets and material variants (`MeshRenderer.variant`); `make_texture` draws small textures.
- **Models from anywhere:** FBX and OBJ files become a `.glb` in the project, an FBX at its real size, and importing the file again after a change replaces the model and keeps its settings. glTF packed with Draco, meshopt, KTX2 or WebP is unpacked once at import, so the game decodes nothing, and a model's lights come in when you place it. `zigame check` names a packed model put in by hand and the command that converts it.
- **Detail that takes care of itself:** an imported model draws fewer triangles as the camera moves away, fading between levels, and on desktop its textures take a quarter of the graphics memory. Nothing to set up; `detail_levels` and `compress` in a file's import settings turn them off. A packaged game grows by the ready-made textures, and the build says by how much.
- **Materials as files:** one surface shared by any number of entities, keeping a glTF's cut-out, double sides and glow.
- **Kits and credits:** bring in a whole asset kit in one call and one checkpoint (`import_assets`), download one only after asking (`fetch_asset`), and keep its credits; a packaged game carries `CREDITS.md`.
- **The Blender art pipeline:** the engine finds, installs and drives Blender on your machine, off the frame with a card in the chat; stages for a creature, six kinds of prop, an island and levels of detail, each checked to a bar (the mesh check finds flips, holes and fins; the rig check bends every bone).
- **Judge a model before placing it:** `render_asset` draws one model from named views with its measurements.
- **Tripo, optional:** link your own Tripo account to make a 3D model from pictures; nothing is sent until you link a key and say yes to the paid step, and the model is cleaned in Blender and shown before it is imported. Built to Tripo's API and not yet tried against the live service.
- **Vertex animation bake (`bake_vat`):** a skinned model's clips baked for crowds, keeping each vertex's colour, metal and glow.

#### Crowds and procedural worlds

- **Crowds:** a deterministic simulation on a job system; flow fields toward target areas, waves from spawn points, units that attack through Health and treat turrets as obstacles; `zigame.crowd` in Lua.
- **Crowds on the GPU:** culling into indirect draws, occlusion, cards in the distance, a mid-distance mesh, vertex-animated units walking out of step, and followers drawn per unit; a demo scene draws a million swarmlings.
- **Procedural worlds:** a generator graph as data (noise, warp, erosion, caves, biomes), planets and terrain volumes you can dig and build on, streamed in chunks with collision, a floating origin, structures by rule and scattering; `zigame.planet` in Lua.

#### Multiplayer

- **Networking core:** one transport over UDP or a seeded simulated network, reliable and unreliable channels, host and join with a relay through the host, and LAN discovery.
- **Lockstep:** inputs exchanged with redundancy and compressed, at a tick rate set per project.
- **Rollback:** local inputs at once, remote ones predicted, re-simulated on a wrong guess, crowds included.
- **State sync:** host-authoritative, with components replicated from the registry, quantised deltas, interpolation, and your own player predicted and corrected. Up to 16 players, each sent only what is near them, and hits judged as the shooter saw them (up to 500 ms back).
- **A dedicated server:** `zigame serve` hosts a state-sync game headless with no player of its own; players join late and leave, and headless bots fill the room for a test (16 bots for 30 minutes used a tenth of one core).
- **In the browser:** a web build joins a host or a server over WebSocket from a link, beside players on UDP; `wss://` through a TLS proxy.
- **Links that can't be wrong:** a join link or `net join` that names no sync model plays the host's, so nothing the engine prints names one; a player on another zigame version is told so in words.
- **A server without graphics:** `zigame-server` runs `serve`, bots and `check` with none of the graphics code; its container image is 97 MB, or 183 MB with debug info.
- **Test without a second machine:** `net_simulate` plays two peers under latency, jitter and loss and compares their worlds; host and join live from the editor, the CLI or MCP; player slots in replays and injected input.
- **The network only when it is yours:** a game opens it in your own play of a trusted project; in a run the agent started it asks you first (`allow_game_network`); an untrusted project, a play test or a replay never does.

#### Play, test and debug

- **A test harness:** `/test`, Record, `/events` and snapshots in the editor; Lua play tests (`tests/*.lua`) in every template, run in the scripts' sandbox under a watchdog.
- **Replays:** a recording from either host replays frame for frame in a second session, so reproducing a bug costs nothing.
- **Debug draw:** colliders, triggers, probes, the frustum, ranges, waypoints, contacts, joints, wheels, water, rooms, motors, ropes, flow fields and chunks over the picture, each layer on per project.
- **Profiling:** a perf overlay and monitor that hold every frame to the project's budget and name what broke it, a memory budget, a Chrome trace of every frame, and a Tracy hook; `zigame bench --render`, `get_perf` and the overlay show the GPU's time pass by pass.
- **Tests side by side:** test files run in parallel and off the editor's frame, so it keeps drawing while the agent runs them, and the GPU starts only for a test that looks at a picture.
- **A crash leaves a trace:** on Linux, a release build of the editor, player or server that dies on a bad memory access prints its stack, and the editor writes a crash report when that setting is on.
- **Drive the editor from outside:** `zigame editor --driver` lets another agent drive the chat through its own locked MCP server (`zigame drive`).

#### Publishing and platforms

- **Publish:** `/publish` builds a release for every platform and tags it, uploads to itch.io with progress, or writes a GitHub workflow that builds on a tag; it says who signs and what players will see.
- **Touch controls:** on a phone the web build shows a stick and the game's buttons, played as a gamepad, from the project's input map or its own layout; a touch-played recording replays natively frame for frame.
- **Code signing:** your own setup in Settings or through the agent (`set_signing`), tested on a scratch program first; a signing failure publishes nothing.
- **Packaging:** a folder, a single file that checks its payload and survives a signature, a macOS `.app`, a Linux tarball, AppImage or `.deb`, an Inno Setup installer for Windows; building for another platform uses that release's pinned runtimes, and a game that cannot start says why.
- **Updates:** a game checks for its new release, verifies it before staging and swaps itself in; with no public key it never checks.
- **The browser:** the engine compiles to WebAssembly and plays a project in a tab through WebGPU, with Lua, Box2D, Jolt, sound, screens and HUD, checked frame for frame against the native build in Chromium, Firefox and Safari; `zigame build --web` zips it for itch.io.
- **macOS:** Metal, Cmd shortcuts, the Mac's own window buttons, and photo mode on Cmd+F11.
- **Linux:** a window on whatever swapchain format the driver offers (Mesa's included), and an AppImage even for a game with no icon.
- **Windows:** a packaged game opens no console window, and loading a library never shows an error box.
- **Steady over hours:** every frame gives its GPU resources back, and a game starts quickly because pipelines are built on first use.
- **Hostile files stay harmless:** every path a project names stays inside it, writes never follow a link out, the sizes and numbers in PNG, glTF, JSON, saves and replays are checked before use, and the readers are fuzzed.
- **Hostile numbers too:** NaN, infinite and huge numbers from scripts, scenes, saves and models are refused or clamped instead of crashing physics, cloth, navigation, fighting, UI or crowds; a joined player cannot exhaust the host's memory or take another's place; large saves load in linear time.
- **Downloads:** `zigame.app` in a signed, notarized `.dmg` for macOS, a `.zip` for Windows and a `.tar.gz` or AppImage for Linux; the app opened from Finder finds your agent CLI.
- **Its own icon:** a z with the accent dot, in the Mac app, the AppImage, the Windows `zigame.exe` (with its name, version and publisher) and the editor's window on Windows and Linux.
- **Smaller games:** an exported game ships without the engine's debug information (a Linux game went from 189 MB to 50 MB); `publish.keep_debug_symbols` keeps it.
- **Web export from a download:** the release carries the browser module and the engine archive, so `zigame build --web` works from the downloaded editor, for a project with its own Zig too.
- **Only what the game needs:** builds leave out Blender sources (`.blend`) and signing certificates (`.pfx`, `.p12`) found in the project folder.
- **Licences travel with every game:** each package and web build carries zigame's MIT licence and `THIRD_PARTY_NOTICES.md`.

#### Templates and example games

- **Five templates:** an empty scene, a 3D sandbox, a platformer, a top-down 2D starter, and `platformer_game`, a finished small game with a title, three levels, level select, options and credits.
- **Afterimage:** a two-player fighting game, Rei against Kai, with rounds, a HUD and a fight camera, online with rollback.
- **Swarmfall:** co-op horde defence against a swarm of six-legged drones made by the art pipeline, in lockstep.
- **Knockabout:** four wobbly workers load a truck together, in state sync.
- **Seedworld:** a procedural planet you can dig and build on with others over the network.
- **Mushroom Forest and Sky Climb:** small finished games grown from the top-down and platformer templates, to open as a copy and take apart.

#### The engine's own tooling

- **For work on the engine itself:** this changelog kept from the commit history (`zig build changelog`), a docs site with a link checker (`zig build docs-site`), the version written in one place, a per-machine performance gate, and the editor's layout measured as numbers (`zigame ui dump`, `zigame ui lint`).

[Unreleased]: https://github.com/Lightning-Studio-Soft/zigame/compare/v1.1.0-rc.4...HEAD
[1.1.0-rc.4]: https://github.com/Lightning-Studio-Soft/zigame/compare/v1.1.0-rc.3...v1.1.0-rc.4
[1.1.0-rc.3]: https://github.com/Lightning-Studio-Soft/zigame/compare/v1.1.0-rc.2...v1.1.0-rc.3
[1.1.0-rc.2]: https://github.com/Lightning-Studio-Soft/zigame/compare/v1.1.0-rc.1...v1.1.0-rc.2
[1.1.0-rc.1]: https://github.com/Lightning-Studio-Soft/zigame/compare/v1.0.0...v1.1.0-rc.1
[1.0.3]: https://github.com/Lightning-Studio-Soft/zigame/compare/v1.0.2...v1.0.3
[1.0.2]: https://github.com/Lightning-Studio-Soft/zigame/compare/v1.0.1...v1.0.2
[1.0.1]: https://github.com/Lightning-Studio-Soft/zigame/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.0.0
