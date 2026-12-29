//! Command-line parsing for the `zigame` binary. Pure: no I/O, no allocation;
//! the runner (`commands.zig`) executes an `Invocation`. The help text takes each
//! subcommand's description from `api.tools` where the command is one of the
//! tools, so the CLI and MCP doors describe themselves with the same words.
const std = @import("std");
const effect_args = @import("effect_args.zig");
const api = @import("../ops/api.zig");
const agent_api = @import("../agent/api.zig");
const setup_report = @import("../agent/setup_report.zig");
const agent_setup_words = @import("agent_setup_words.zig");
const runtimes = @import("../package/runtimes.zig");
const engine_list_publish = @import("../package/engine_list_publish.zig");
const engine_store_start = @import("../package/engine_store_start.zig");
const net_address = @import("net_address.zig");
const OldWord = @import("../ecs/old_name.zig").OldWord;
/// What an old command or flag is called now.
pub const old_commands = @import("old_commands.zig");
const rumble_patterns = @import("../runtime/rumble_patterns.zig");

pub const Command = enum {
    editor,
    new,
    run,
    build,
    check,
    screenshot,
    /// `zigame capture <dir>` — a full-resolution still, or a replay as an
    /// image sequence and a video (docs/RENDERING.md → "Capture").
    capture,
    /// `zigame play-look <dir> "90 up:hold" "25 jump"` — play a list of moments
    /// and picture each (docs/TESTING.md → "Play and look in one call").
    play_look,
    sound,
    scene,
    mcp,
    schema,
    /// `zigame how-to <dir> <question> [--detail]` — ask the engine how to do
    /// something (the `how_to` tool).
    how_to,
    undo,
    redo,
    /// `zigame test <dir>` — run the project's scripted play tests.
    @"test",
    /// `zigame events <dir>` — print the event trace.
    events,
    /// `zigame bench <dir>` — measure frame time by system, headless.
    bench,
    /// `zigame snapshot <dir> <name>` — save the live world for a test, or
    /// `<dir> ls` to list the ones on disk.
    snapshot,
    /// `zigame replay <dir> ls` — the recordings in `replays/`. Running one is
    /// `zigame run <dir> --replay <file>`: the same op, the same rules.
    replay,
    /// `zigame history [dir]` — the checkpoint list (docs/HISTORY.md).
    history,
    /// `zigame start-history [dir]` — the first checkpoint of a project that
    /// has no history.
    start_history,
    /// `zigame checkpoint <dir> <summary>` — save the project's work as one.
    checkpoint,
    /// `zigame trail <dir>` — what the person changed in this copy, the agent's
    /// `edit_trail` (docs/HISTORY.md → "The edit trail").
    trail,
    /// `zigame rollback <dir> <id>` — restore an older checkpoint's tree.
    rollback,
    /// `zigame version [dir] save|list|delete` — named versions. Bare
    /// `zigame version` still prints the engine version.
    version_history,
    /// `zigame fork [dir] new|list|switch|main|compare` — branches.
    fork,
    /// `zigame aside [dir] list|restore|delete` — files that were kept aside.
    aside,
    /// `zigame scenes <dir> ls|new|duplicate|rename|start|rm` — the scene
    /// FILES: list them, make one, copy one, rename one and every
    /// reference to it, pick the start scene, delete one.
    scenes,
    /// `zigame asset <dir> add|ls|rm` — bring files in, see what is there,
    /// take one out (docs/ASSETS.md).
    asset,
    /// `zigame prefab <dir> ls|make|instantiate|apply|revert` — prefab files
    /// and their instances in the default scene (docs/PROJECT_FORMAT.md →
    /// "Prefabs").
    prefab,
    /// `zigame vars <dir> ls|set|add` — the game's variables in the default
    /// scene: read them, or write one and save the scene (docs/PROJECT_FORMAT.md).
    vars,
    /// `zigame input <dir> ls|set|rm` — the project's input map: what every
    /// action is bound to, and rebinding one (docs/PROJECT_FORMAT.md).
    input,
    /// `zigame rumble <dir>` — shake this machine's controller once, through
    /// the `rumble` op, and wait it out (docs/PROJECT_FORMAT.md -> "Rumble").
    rumble,
    /// `zigame fighter <dir> frames <moveset>` — a moveset's frame data, from
    /// the file and measured (the `fighter_frames` op, docs/FIGHTING.md).
    fighter,
    /// `zigame vat <dir> <model>` — a model's clips baked to vertex animation
    /// as a crowd draws them, reported (the `bake_vat` op, docs/SCALE.md).
    vat,
    /// `zigame sfx <dir> [preset]` — a sound effect made by the engine's own
    /// synthesiser, written with its recipe and credit (the `make_sound` op,
    /// docs/AUDIO.md → "Making sounds and music").
    sfx,
    /// `zigame music <dir> [mood]` — a looping track made by the engine's
    /// composer (the `make_music` op).
    music,
    /// `zigame texture <dir> <shape> [size]` — a small PNG drawn by the engine,
    /// credited as made (the `make_texture` op, docs/ASSETS.md → "Made assets").
    texture,
    /// `zigame timeline <dir> ls|show|fields|shots|set|add|rm|strip|play` — a
    /// scene on a time line: read, changed, and looked at (docs/STORY.md →
    /// "From the command line and the agent").
    timeline,
    /// `zigame effect <dir> ls|show|make|strip|check|bake|sprites` — effect
    /// files (docs/EFFECTS.md): `effect_commands.zig`.
    effect,
    /// `zigame remove-file <dir> <path>` — one file nothing uses, out of the
    /// project (the `remove_file` op, docs/PROJECT_FORMAT.md → "Removing a file").
    remove_file,
    /// `zigame screen <dir> ls|layout|check` — the game's screens: what it has,
    /// one of them measured for a window size, and what is wrong with any of them
    /// (docs/UI.md).
    screen,
    /// `zigame planet <dir> stats|regenerate|dig|fill|smooth` — the
    /// procedural worlds (docs/PROCGEN.md): what a Planet or TerrainVolume
    /// has streamed, a region generated again, one edit written to its log.
    planet,
    /// `zigame copies <dir> ls|place|remove <id>`: the copies of a `ModelScatter`, one by one (`list_copies` and
    /// `edit_copies`, docs/RENDERING.md → "Many copies of a model").
    copies,
    /// `zigame theme <dir> ls|set <preset>` — the one sheet a game's UI is
    /// styled from (docs/UI.md → "Theme").
    theme,
    /// Game window defaults saved in project.json.
    window,
    /// Saved simulation mode, gravity and collision layers.
    physics,
    audio,
    rendering,
    /// `zigame perf <dir>` — why the game is slow: what a frame spends, on
    /// what and on whom, and the next step (docs/TESTING.md). With `ls` or
    /// `set <json-object>`, the budgets the game is held to (project.json
    /// `perf`, docs/PROJECT_FORMAT.md).
    perf,
    /// `zigame network <dir> ls|set <json-object>` — how the game plays over
    /// the network (project.json `net`: the lockstep tick rate, how far state
    /// sync tells of a thing and what a client may cost).
    network,
    /// `zigame crowd <dir> stats [--json]` — every `Crowd`'s units, steps and
    /// per-phase milliseconds, the `crowd_stats` op (docs/SCALE.md).
    crowd,
    /// `zigame cloth <dir> stats [--json]` — every `Cloth` garment's particles,
    /// contacts, penetration telemetry and step time (`cloth_stats` op).
    cloth,
    /// `zigame animation <dir> states <entity> [--frames N] [--json]` — where a
    /// character's animation state machine is, after N frames of play
    /// (`animation_states` op, docs/RENDERING.md -> "State machines"), and
    /// `zigame animation <dir> graph <entity|file> [--out g.png] [--frames N]` —
    /// the machine drawn to a PNG (`animation_graph` op).
    animation,
    /// `zigame limbs <dir> [--seconds N] [--json]` — every `LimbIk` limb with
    /// its reach, contact drift and palm angle (`limb_stats` op).
    limbs,
    /// Inspect the skin and coat of one model or entity.
    check_creature,
    /// `zigame nav <dir> report | route <from> <to>` — what of the level can be
    /// walked on and how its agents do, and the way between two places
    /// (`nav_report` and `nav_route` ops, docs/NAVIGATION.md → "Seeing it").
    nav,
    /// `zigame ragdolls <dir> [--seconds N] [--json]` — every character that can
    /// fall, its body, and how it lies (`ragdoll_stats` op).
    ragdolls,
    /// `zigame body <dir> make|show assets/x.glb` — the physics body of a skinned
    /// model: fitted and saved beside it, or read back (`make_body`, `get_body`;
    /// docs/PHYSICS.md -> "A body from a skeleton").
    body,
    /// `zigame progress <dir> ls [--json] | reset` — the game's levels with
    /// what the player earned in each and the options they chose
    /// (`progress.json` beside the saves; docs/PROJECT_FORMAT.md -> "Levels
    /// and progression").
    progress,
    /// `zigame player <dir> ls | set | bind | clear | once | reset` — a
    /// player's own controls and options, kept beside the saves
    /// (docs/CONTROLS.md -> "The player's own settings").
    player,
    metadata,
    /// `zigame snap <dir> ls|set <json-object>` — the gizmo's snapping steps
    /// in project.json `editor.snap` (docs/PROJECT_FORMAT.md → "editor").
    snap,
    /// `zigame environment <dir> ls|set <json-object>|preset <noon|sunset|night>`
    /// — the scene's sky, sky lighting, fog and shadow quality
    /// (docs/PROJECT_FORMAT.md → "Environment").
    environment,
    /// `zigame weather <dir> ls | set <kind|json-object> [--in <seconds>]` — the
    /// scene's `Weather` (docs/RENDERING.md → "Weather").
    weather,
    /// `zigame style <dir> ls [--json] | set <name> [--json]` — the art style
    /// the whole game is drawn in (docs/RENDERING.md → "Art styles").
    style,
    /// `zigame camera <dir> ls|set <json-object>|rm <slot|name>` — the saved
    /// camera views in project.json `editor.cameras`.
    camera,
    /// `zigame tags <dir> ls|set <tag> <color|auto>` — the colour each tag's
    /// chip is drawn in, in the scene tree (project.json `editor.tag_colors`).
    tags,
    /// `zigame strings <dir> ls|set <key> <value>|rm <key>` — the table a game
    /// is translated by (docs/UI.md → "The strings table").
    strings,
    /// `zigame subtitles <dir> ls|set|rm|speaker|place` — the words of the
    /// game's sounds (docs/AUDIO.md → "Subtitles").
    subtitles,
    /// `zigame colorblind <dir> <picture.png>` — which colours of a picture look
    /// alike to somebody (docs/CONTROLS.md → "Colours").
    colorblind,
    /// `zigame docs components` — print the generated built-in component table
    /// (the one `docs/PROJECT_FORMAT.md` carries), or write it back into a file
    /// between the generated markers with `--out <file>`. `zigame docs
    /// effects` does the same for the effect file (`docs/EFFECTS.md`), and
    /// `zigame docs features` prints or writes `docs/FEATURES.md`, the whole page.
    docs,
    /// `zigame features [words]` — what zigame can do, or where one thing is and
    /// what it needs: the chat's `/help <words>`, in a terminal.
    features,
    /// `zigame agent-setup [agent] [install | sign-in]` — the setup card's steps in
    /// a terminal: which coding agents are here, what each costs, and getting one.
    agent_setup,
    /// `zigame doctor` — what this computer has of what zigame needs.
    doctor,
    /// `zigame ui dump|lint|shots <dir>` — measure the editor's own layout
    /// headless (docs/TESTING.md → "The UI dump and lint"): the widget tree
    /// with rects and source lines, the rules over it, or a PNG per pane.
    ui,
    /// `zigame update-check <dir>` — dev-only: run one update check (and
    /// stage, if a newer build verifies) against the `zigame-launch.json` in
    /// `<dir>`, print what it decided, and stop short of the swap (that only
    /// ever happens on the *next* start, `update.applyPendingIn`).
    update_check,
    /// `zigame update check` — is a newer zigame out? Asks GitHub now, the
    /// editor's **Check for updates** (`package/engine_release.zig`); no `<dir>`.
    update,
    /// `zigame runtimes [ls|fetch <target|all>]` — the per-OS `zigame`
    /// launchers a bundle for another platform ships (docs/PACKAGING.md →
    /// "Cross-packaging"): what this engine pins, what is cached, and a
    /// download on demand. Per user, so no project directory.
    runtimes,
    /// `zigame engine ls|fetch` — the zigame versions kept side by side, so a
    /// project runs on the one it names (docs/PACKAGING.md → "Engines kept
    /// side by side").
    engine,
    /// `zigame upgrade <dir> [again|report|take|leave] [--to <version>] [--try]`:
    /// an upgrade tried on a copy, compared, then taken as one checkpoint
    /// (docs/PACKAGING.md → "Upgrading a project").
    upgrade,
    /// `zigame behaviour <dir> [ls] | on|off <name|all>`: where zigame does
    /// something else than an older one did, and which way the project has it
    /// (docs/PROJECT_FORMAT.md → "Behaviour").
    behaviour,
    /// `zigame saves <dir> [ls] | keep <slot> [--name <name>] | check [<name>]`:
    /// the saved games, one of them kept as a sample, and every sample loaded
    /// to see what a player would lose (docs/PROJECT_FORMAT.md → "Sample
    /// saves").
    saves,
    /// `zigame publish-workflow <dir> [--targets a,b] [--force]` — "Publish
    /// from GitHub": the `write_publish_workflow` op (docs/PACKAGING.md).
    publish_workflow,
    /// `zigame agent-files <dir>` — regenerate the project's agent guide
    /// (`AGENTS.md`, `.claude/CLAUDE.md`) from this engine's descriptions, the
    /// `write_agent_files` op (docs/PROJECT_FORMAT.md → "The agent guide").
    agent_files,
    /// `zigame agent-model <dir> [<model>|default] [--effort <level>|default]
    /// [--agent claude|codex|gemini|antigravity] [--json]` — the model and reasoning effort
    /// the project's agent CLI starts with, the `set_agent_model` op
    /// (docs/EDITOR.md → "Choosing the agent and model").
    agent_model,
    /// `zigame native <dir> [--force] [--json]` — build the project's native
    /// code (`src/`) and say what it registers, the `build_native` op
    /// (docs/PROJECT_FORMAT.md → "Native code").
    native,
    /// `zigame eval <dir> <expression>` — one read-only Lua expression against
    /// the default scene (docs/SCRIPTING.md → "The console").
    eval,
    /// `zigame lua <dir> "<chunk>" [--json]` — a chunk of Lua with the scripts'
    /// API against the default scene; a change is one `edit:` checkpoint (the
    /// `run_lua` op, docs/SCRIPTING.md → "The agent's Lua", D24 as amended).
    lua,
    /// `zigame signing ls|set <json-object>|test` — code signing on THIS
    /// machine (the person's own `signing.json`, never a project's). No `<dir>`.
    signing,
    /// `zigame trust ls | add <dir> | rm <dir>` — the folders this user trusts
    /// to run their own code (the per-user `trusted.json` the editor's trust
    /// card and Settings > Privacy keep; never a project's). No `<dir>` for `ls`.
    trust,
    /// `zigame turbo ls | check <policy> | log [run-id] | new <policy>` — Turbo mode's
    /// policies and run logs, this user's own (`cli/turbo_command.zig`). No `<dir>`.
    turbo,
    /// `zigame lanes <dir> [ls] | new [name] [--agent-id ID] [--label TEXT] | stop <name> | rm <name> [--force] [--discard]
    /// | merge <name> [--plan] [--take ...] [--files ...] [--entities ...] | keep [--max-kept N] [--upload | --no-upload]`
    /// — the project's lanes, copies at `.claude/worktrees/` (`cli/lanes_commands.zig`).
    lanes,
    /// `zigame worker <lane dir>` — a lane's headless worker, started by the editor or `zigame mcp`;
    /// its token comes on standard input, never the command line (`lanes/worker.zig`).
    worker,
    /// `zigame publish <dir> [--bump …] [--upload]` — build a release; `ls`,
    /// `set`, `plan` and `upload` are its other actions.
    publish,
    /// `zigame add [dir] <url>[#rev]` — fetch a package into `packages/` and
    /// pin it (docs/PROJECT_FORMAT.md → "Packages").
    add,
    /// `zigame packages [dir] ls|add|update|rm` — the project's packages.
    packages,
    /// `zigame permissions <dir> ls | add | deny | rm | reset | bypass` — what
    /// decides whether the agent asks in the project: the person's alone.
    permissions,
    /// `zigame net simulate|host|join <dir>` — netcode (docs/NETWORKING.md):
    /// N sessions through the simulated network in this process, or a live
    /// match over UDP hosted here or joined at an address.
    net,
    /// `zigame tool <dir> ls | <name> [json]` — the project's own tools
    /// (`tools/*.lua`): list them, or run one as the person.
    tool,
    /// `zigame blender <dir> status|setup|run|render|export|check` — the art
    /// pipeline (docs/ASSETS.md → "The art pipeline"): Blender
    /// found or installed for this user, a script or a stage run, views
    /// rendered, a `.blend` exported to `assets/`, a stage checked.
    blender,
    /// `zigame tripo key set|clear|status` — the person's own Tripo key, no
    /// `<dir>`; `zigame tripo <dir> check|generate|poll|download|clean|import|jobs|budget`
    /// — a Tripo job one step at a time (docs/ASSETS.md → "Tripo").
    tripo,
    /// `zigame drive <file> status|transcript|send|answer|decide|stop|capture|dismiss`
    /// — drive a running editor started with `--driver <file>`.
    /// Not an
    /// `ops` door: it drives the editor's UI, like `zigame ui dump`.
    drive,
    help,
    version,
};

/// `zigame blender <dir> <action>`. `setup` is the person's (never a tool):
/// it downloads Blender onto this machine.
pub const BlenderAction = enum { status, setup, run, stage, stages, render, @"export", check };

/// `zigame blender <dir> check <kind> <file>`.
pub const BlenderCheckKind = enum { mesh, rig, animation };

/// `zigame scene <dir> <action>`.
///
/// There is deliberately no `select` here: the selection is live session state,
/// not a file, so one `zigame` process could not hand it to the next — a CLI
/// `select` would only ever report an empty one. Its doors are the editor's
/// click and the MCP `select` / `get_selection` tools against a running session
/// (`zigame mcp`, the editor), exactly as `play` and `pause` have no CLI either.
pub const SceneAction = enum { ls, get, spawn, set, rename, rm, save, reparent, duplicate, move, rotate, scale, ragdoll, @"break", pose, bones, shapes, aim, place, edit, read, unpack };

/// `zigame version [dir] <action>` (docs/HISTORY.md).
pub const VersionAction = enum { save, list, delete };

/// `zigame fork [dir] <action>`. `compare` lives here because comparing two
/// lines of work is what forks are for; either side may be any revision.
pub const ForkAction = enum { new, list, @"switch", main, compare };

/// `zigame aside [dir] <action>`.
pub const AsideAction = enum { list, restore, delete };

/// `zigame scenes <dir> <action>`. There is no `load` or `active`: which
/// scenes are loaded, and which one new entities go to, is live session state
/// one process cannot hand the next — their doors are the editor's `/scenes`
/// sheet and the MCP tools, like the selection's.
pub const ScenesAction = enum { ls, new, duplicate, rename, start, rm };

/// `zigame asset <dir> <action>`. `reveal` is deliberately absent: opening a
/// file manager is the editor's job, not a command's.
pub const AssetAction = enum { add, ls, rm, fetch, credit, render, borrow };

/// `zigame prefab <dir> <action>` (docs/PROJECT_FORMAT.md → "Prefabs").
pub const PrefabAction = enum { ls, make, instantiate, apply, revert };

/// `zigame ui <action> <dir>`. `dump` prints one frame's widget tree, `lint`
/// the rule findings over it, `shots` writes a PNG per pane under `.zigame/ui/`.
pub const UiAction = enum { dump, lint, shots };

/// Which part of the shell `zigame ui` measures. Mirrors `editor/ui_dump.Pane`
/// — the parser is core-tier and may not import the editor, so the runner maps
/// one onto the other and a test in `editor/ui_dump_tests.zig` (which can see
/// both) asserts the two lists stay identical.
pub const UiPane = enum { shell, chat, preview, drawer, welcome, tour, views, graph };

/// `zigame vars <dir> <action>`. `set` writes a value, `add` adds to a number;
/// both save the scene, like every other CLI edit.
pub const VarsAction = enum { ls, set, add };

/// `zigame input <dir> <action>`. `set` rebinds one action and `rm` deletes
/// it; `context` writes one of the map's contexts; `haptics on|off` flips the
/// project's rumble switch and `players N` says how many people play at this
/// machine; `join`, `hands` and `join_actions` set the join screen up, and
/// `controls` says which actions a player has. Each rewrites `project.json`.
pub const InputAction = enum { ls, set, rm, context, haptics, rumble, lights, lost_controller, drop_in, players, controllers, join, hands, join_actions, controls };

/// `zigame screen <dir> <action>`.
pub const ScreenAction = enum { ls, layout, check };

/// `zigame theme <dir> <action>`; `fonts` lists the faces a theme can name,
/// `fonts add <name>...` copies bundled ones in (docs/ASSETS.md -> "Bundled fonts").
pub const ThemeAction = enum { ls, set, fonts };
/// `zigame planet <dir> <action>`: stats, regenerate, or one of the three edits.
pub const PlanetAction = enum { stats, regenerate, dig, fill, smooth };
/// `zigame copies <dir> <action>`: list a `ModelScatter`'s copies, put one in or take some out.
pub const CopiesAction = enum { ls, place, remove };
/// `zigame timeline <dir> <action>`: read a time line's file, change it, or play it
/// with nobody watching and look at the pictures.
pub const TimelineAction = enum { ls, show, fields, shots, set, add, rm, strip, play };
pub const WindowAction = enum { ls, set };
pub const PhysicsAction = enum { ls, set };
pub const AudioAction = enum { ls, set };
/// Read or patch project rendering defaults.
pub const RenderingAction = enum { ls, set };
/// Read or patch the frame budget (`perf`).
pub const PerfAction = enum { ls, set };
/// Read or patch the network settings (`net`).
pub const NetworkAction = enum { ls, set };

/// `zigame net simulate|host|join`, and `told`: who is told of what.
pub const NetAction = enum { simulate, host, join, serve, told };
/// `zigame crowd <dir> <action>`: the crowds' numbers. Spawning and killing
/// are live session state with no CLI door, like the selection.
pub const CrowdAction = enum { stats };
/// `zigame cloth <dir> <action>`: cloth simulation diagnostics.
pub const ClothAction = enum { stats };
/// `zigame animation <dir> <action>`: a character's animation state machine.
pub const AnimationAction = enum { states, graph };
/// `zigame nav <dir> <action>`: the walkable ground, or a way over it.
pub const NavAction = enum { report, route };
/// What only `zigame nav` is told: metres.
pub const NavOptions = struct {
    /// How tall the walker is, and what it can do beside walking.
    height: ?f32 = null,
    jump_far: ?f32 = null,
    jump_up: ?f32 = null,
    drop: ?f32 = null,
    /// The floor of the storey a map shows.
    floor: ?f32 = null,

    /// Read one of them. Answers false for a key that is none of these.
    fn take(self: *NavOptions, key: []const u8, value: []const u8) ParseError!bool {
        const own = if (std.mem.eql(u8, key, "height"))
            &self.height
        else if (std.mem.eql(u8, key, "jump-far"))
            &self.jump_far
        else if (std.mem.eql(u8, key, "jump-up"))
            &self.jump_up
        else if (std.mem.eql(u8, key, "drop"))
            &self.drop
        else if (std.mem.eql(u8, key, "floor"))
            &self.floor
        else
            return false;
        const metres = std.fmt.parseFloat(f32, value) catch return error.InvalidOptionValue;
        if (!std.math.isFinite(metres) or (metres < 0 and own != &self.floor)) return error.InvalidOptionValue;
        own.* = metres;
        return true;
    }
};
/// `zigame body <dir> <action>`: a skinned model's physics body.
pub const BodyAction = enum { make, show };
/// `zigame progress <dir> <action>`: read the player's progress, or forget it.
pub const ProgressAction = enum { ls, reset };
/// `zigame player <dir> <action>`: a player's own controls and options.
pub const PlayerAction = enum { ls, set, bind, clear, once, reset };
/// Read, patch or test this machine's signing setup (`signing`).
pub const SigningAction = enum { ls, set, @"test" };
/// The trusted folders: list them, trust one, forget one (`trust`).
pub const TrustAction = enum { ls, add, rm };
/// `zigame update <action>`: `check` asks GitHub for the newest zigame now;
/// `apply` updates this copy of zigame and `rollback` goes back
/// (docs/PACKAGING.md → "zigame updates itself"); `finish-msi` is the MSI
/// install's helper, started by zigame itself; `new-key`, `sign` and
/// `sign-engines` are the maintainer's, making the release's signed
/// `zigame-update.json` and `zigame-engines.json`.
pub const UpdateAction = enum { check, apply, rollback, channel, @"finish-msi", @"new-key", sign, @"sign-engines" };
/// `zigame engine <action>`: the versions known and kept, or download one.
pub const EngineAction = enum { ls, fetch, keep };
/// `zigame behaviour <dir> <action>`: list the changes, or turn one.
pub const BehaviourAction = enum { ls, on, off };
/// `zigame saves <dir> <action>`: list the saved games, keep one as a sample,
/// or load the samples.
pub const SavesAction = enum { ls, keep, check };
/// `zigame upgrade <dir> <action>`: the try's next step (`api.UpgradeAction`).
pub const UpgradeAction = api.UpgradeAction;
/// Turbo mode's files: the policies, one policy's rules, the run logs, a new
/// policy copied from safe (`turbo`).
pub const TurboAction = enum { ls, check, log, new };
/// The project's lanes: list, make, stop a worker, take one away, merge one back, the
/// person's kept-copies settings (`lanes`).
pub const LanesAction = enum { ls, new, stop, rm, merge, keep };
pub const MetadataAction = enum { ls, set };
/// Read or patch the gizmo's snapping steps (`editor.snap`).
pub const SnapAction = enum { ls, set };
/// The saved camera views (`editor.cameras`).
pub const CameraAction = enum { ls, set, rm };
/// The scene tree's tag colours (`editor.tag_colors`).
pub const TagsAction = enum { ls, set };
/// What the person always allows in the project.
pub const PermissionsAction = enum { ls, rm, reset, add, deny, bypass };
/// The scene's `Environment`: read it, patch fields, or apply a sun preset.
pub const EnvironmentAction = enum { ls, set, preset };
/// The scene's `Weather`: read it, or have another.
pub const WeatherAction = enum { ls, set };

/// `zigame style <dir> <action>`: list the styles, or dress the game in one.
pub const StyleAction = enum { ls, set };

/// `zigame runtimes <action>`: list the pinned runtimes, fetch one or all, or
/// (the maintainer's) pin a release's runtimes into the engine, or wrap this
/// zigame in its platform's editor downloads (`package/editor_downloads.zig`).
pub const RuntimesAction = enum { ls, fetch, pin, bundle };

/// `zigame strings <dir> <action>`.
pub const StringsAction = enum { ls, set, rm };
/// `zigame subtitles <dir> <action>`: the words of the game's sounds.
pub const SubtitlesAction = enum { ls, set, rm, speaker, place };
/// `zigame fighter <dir> frames <moveset>`.
pub const FighterAction = enum { frames };
/// `zigame tripo key <action>`: the person's own key, never a tool.
pub const TripoKeyAction = enum { set, clear, status };
/// `zigame tripo <dir> <action>` (docs/ASSETS.md → "Tripo").
pub const TripoAction = enum { check, generate, poll, download, clean, import, jobs, budget };
/// `zigame drive <file> <action>`: one driver tool each.
pub const DriveAction = enum { status, transcript, send, answer, decide, stop, capture, dismiss };

/// `zigame publish <dir> [action]`. No action builds a release; `upload`
/// pushes a built one to itch.io and `connect` installs and logs in butler —
/// the person's, never the agent's.
pub const PublishAction = enum { ls, set, plan, upload, connect };

/// `zigame packages [dir] <action>`. `add` is `zigame add` again, so the
/// group has all four verbs in one place.
pub const PackagesAction = enum { ls, add, update, rm };

/// `zigame docs <what>`: what the engine writes about itself. The built-in
/// component table every component's own `description`/`tooltip`s generate
/// (`components/docs.zig`), the page on everything zigame can do
/// (`project/features_page.zig`), and the tables of the effect file
/// (`effects/reference.zig`).
pub const DocsWhat = enum { components, features, effects };

/// What `zigame agent-setup <agent>` may do.
pub const SetupAction = agent_setup_words.Action;

/// How `zigame ui dump` prints.
pub const UiFormat = enum { tree, json };

/// **Which of the editor's two layouts `zigame ui` measures.** The preview's
/// toolbar is drawn only while the pointer is over the picture, so a resting
/// dump does not contain it; `hover` parks the pointer in the middle of the
/// preview first. Mirrors `editor/ui_dump.Run.State` (the parser may not import
/// the editor; `ui_dump_tests.zig` asserts the two lists stay identical).
pub const UiState = enum { rest, hover };

/// `zigame ui --theme standard|high-contrast`: which editor palette the panes
/// are drawn in.
pub const UiTheme = enum { standard, high_contrast };

pub const Template = enum { empty, sandbox3d, platformer, top_down_2d, platformer_game };

/// `new --example <name>`: one of the finished example games
/// (`project/templates.zig` `examples`; `cli/args_tests.zig` asserts the two
/// lists stay identical). Created exactly like a template — a copy.
pub const Example = enum { mushroom_forest, sky_climb, afterimage, seedworld, swarmfall, knockabout };

/// A parsed command line.
pub const Invocation = struct {
    command: Command,
    /// True when no command was given (`zigame` alone, e.g. a double-clicked
    /// executable): the editor opens the current directory when it is a project
    /// and the welcome sheet otherwise, with no "not a project" note.
    implicit: bool = false,
    /// Project directory; null means the current directory (only `editor` allows it).
    dir: ?[]const u8 = null,
    scene_action: ?SceneAction = null,
    version_action: ?VersionAction = null,
    fork_action: ?ForkAction = null,
    aside_action: ?AsideAction = null,
    asset_action: ?AssetAction = null,
    prefab_action: ?PrefabAction = null,
    /// `prefab instantiate --parent <id>`: the entity the instance goes under.
    parent: ?u32 = null,
    /// `prefab revert --component <Name>`: revert only this component.
    component: ?[]const u8 = null,
    /// `scene read --components A,B`: answer only these components of each entity.
    components: ?[]const u8 = null,
    /// `prefab revert --component <Name> --field <name>`: only this field.
    field: ?[]const u8 = null,
    scenes_action: ?ScenesAction = null,
    ui_action: ?UiAction = null,
    runtimes_action: ?RuntimesAction = null,
    docs_what: ?DocsWhat = null,
    /// `zigame signing <action>`.
    signing_action: ?SigningAction = null,
    /// `zigame trust <action>`.
    trust_action: ?TrustAction = null,
    /// `zigame update <action>`.
    update_action: ?UpdateAction = null,
    /// `zigame engine <action>`.
    engine_action: ?EngineAction = null,
    /// `zigame upgrade <dir> <action>`; `start` when none is named.
    upgrade_action: ?UpgradeAction = null,
    /// `zigame behaviour <dir> <action>`; `ls` when none is named.
    behaviour_action: ?BehaviourAction = null,
    /// `zigame saves <dir> <action>`; `ls` when none is named.
    saves_action: ?SavesAction = null,
    /// `upgrade --try`: compare, and stop before taking it.
    try_only: bool = false,
    /// `zigame agent-setup <agent> [action]`.
    setup_agent: ?agent_api.Provider = null,
    /// `zigame agent-setup git [install]`.
    setup_git: bool = false,
    setup_action: ?SetupAction = null,
    /// The words after it (`agent_setup_words.zig`).
    setup_words: []const []const u8 = &.{},
    /// `zigame turbo <action>`.
    turbo_action: ?TurboAction = null,
    /// `zigame lanes <dir> <action>`.
    lanes_action: ?LanesAction = null,
    /// `lanes new --agent-id ID`: the subagent a lane belongs to.
    agent_id: ?[]const u8 = null,
    /// `lanes new --label TEXT`: what a lane is for.
    label: ?[]const u8 = null,
    /// `lanes merge --plan`: say what the merge would do and write nothing.
    merge_plan: bool = false,
    /// `lanes merge --take lane|main`, or `--take <item>=lane|main,...` per item.
    merge_take: ?[]const u8 = null,
    /// `lanes merge --files a,b`: take only these files from the lane.
    merge_files: ?[]const u8 = null,
    /// `lanes merge --entities scenes/main.json#4,...`: take only these entities.
    merge_entities: ?[]const u8 = null,
    /// `lanes keep --max-kept N`: how many lanes' kept forks to keep.
    max_kept: ?u32 = null,
    /// `lanes keep --no-upload`: stop pushing each kept fork to the remote
    /// (`--upload`, publish's flag, turns it on).
    no_upload: bool = false,
    /// `--trust`: the answer to the trust question given ahead — a folder this
    /// user has not trusted is trusted (and remembered) without asking
    /// (`cli/trust_open.zig`; `ZIGAME_TRUST=1` says the same).
    trust: bool = false,
    /// `--this-engine`: open the project in the zigame that was started, this
    /// time, whatever version it names (`cli/engine_commands.zig`;
    /// `ZIGAME_THIS_ENGINE=1` says the same). Nothing is written.
    this_engine: bool = false,
    vars_action: ?VarsAction = null,
    input_action: ?InputAction = null,
    screen_action: ?ScreenAction = null,
    theme_action: ?ThemeAction = null,
    planet_action: ?PlanetAction = null,
    copies_action: ?CopiesAction = null,
    timeline_action: ?TimelineAction = null,
    window_action: ?WindowAction = null,
    physics_action: ?PhysicsAction = null,
    audio_action: ?AudioAction = null,
    rendering_action: ?RenderingAction = null,
    /// Null: the report itself.
    perf_action: ?PerfAction = null,
    network_action: ?NetworkAction = null,
    crowd_action: ?CrowdAction = null,
    cloth_action: ?ClothAction = null,
    effect_action: ?effect_args.Action = null,
    /// What only `effect` takes.
    effect: effect_args.Options = .{},
    animation_action: ?AnimationAction = null,
    nav_action: ?NavAction = null,
    nav: NavOptions = .{},
    body_action: ?BodyAction = null,
    progress_action: ?ProgressAction = null,
    player_action: ?PlayerAction = null,
    metadata_action: ?MetadataAction = null,
    snap_action: ?SnapAction = null,
    environment_action: ?EnvironmentAction = null,
    weather_action: ?WeatherAction = null,
    /// `weather set <kind> --in <seconds>`: how long the change takes.
    in_seconds: ?f64 = null,
    style_action: ?StyleAction = null,
    camera_action: ?CameraAction = null,
    tags_action: ?TagsAction = null,
    /// `zigame permissions <dir> <action>`.
    permissions_action: ?PermissionsAction = null,
    strings_action: ?StringsAction = null,
    subtitles_action: ?SubtitlesAction = null,
    fighter_action: ?FighterAction = null,
    /// `vat --clips A,B`: the clips to bake (all when absent).
    clips: ?[]const u8 = null,
    /// `fighter frames --move NAME`: one move only.
    move: ?[]const u8 = null,
    /// `zigame publish <dir> <action>`; null builds a release.
    publish_action: ?PublishAction = null,
    /// `zigame blender <dir> <action>`.
    blender_action: ?BlenderAction = null,
    /// `zigame blender <dir> check <kind> <file>`.
    blender_check: ?BlenderCheckKind = null,
    /// `zigame tripo key <action>`.
    tripo_key_action: ?TripoKeyAction = null,
    /// `zigame tripo <dir> <action>`.
    tripo_action: ?TripoAction = null,
    /// `zigame drive <file> <action>`.
    drive_action: ?DriveAction = null,
    /// `zigame drive <file>`: the file a running editor wrote its driver's
    /// port and token to.
    drive_file: ?[]const u8 = null,
    /// `drive <file> transcript --detail`: each entry's whole text;
    /// `how-to --detail`: more hits, each whole;
    /// `screen layout --detail`: every row of a list that is in sight.
    detail: bool = false,
    /// A language of the game by its tag: whose table `strings` reads and writes, what
    /// `screen layout` and `screen check` measure in and what `run` starts with.
    language: ?[]const u8 = null,
    /// Every `--size` there was, in their order; `width` and `height` are the last.
    sizes: [max_sizes][2]u32 = @splat(.{ 0, 0 }),
    size_count: u8 = 0,
    /// `editor --driver <file>`: open the editor's driver and write its
    /// port and token there.
    driver: ?[]const u8 = null,
    /// `blender run --stage <name>`: a shipped pipeline stage instead of a script.
    stage: ?[]const u8 = null,
    /// `blender run --params <json-object>`: the script's `zigame.params`.
    params: ?[]const u8 = null,
    /// `blender stage --spawn <json>`: where the stage's model stands in the scene.
    spawn: ?[]const u8 = null,
    /// `blender run --file art/<name>.blend`: the file the script runs against.
    file: ?[]const u8 = null,
    /// `blender render --views front,three_quarter,turntable`.
    views: ?[]const u8 = null,
    /// `blender export --to assets/….glb`; `upgrade --to <version>`, the
    /// version to upgrade to (this zigame's when none is named).
    to: ?[]const u8 = null,
    /// `blender render|export|check --object <name>`.
    object: ?[]const u8 = null,
    /// `blender run --background`: headless even when a window is connected.
    background: bool = false,
    /// `zigame packages [dir] <action>`.
    packages_action: ?PackagesAction = null,
    /// `add|packages update --rev <branch|tag|commit>`: which revision of a
    /// package to fetch (a `#rev` on the URL says the same).
    rev: ?[]const u8 = null,
    /// `publish --bump none|patch|minor|major` (the version moves before the
    /// build); an explicit version goes to `release_version` instead.
    bump: api.PublishBump = .none,
    /// `publish --bump 1.2.0`: publish exactly this version.
    release_version: ?[]const u8 = null,
    /// `publish --upload`: after the build, push it to itch.io with butler.
    /// Explicit on purpose — an upload puts the game in front of players.
    upload: bool = false,
    /// `publish --butler <path>`: which butler to run.
    butler: ?[]const u8 = null,
    /// `zigame input set` flags: each list REPLACES that source's bindings and
    /// a null one leaves it alone (comma-separated on the command line).
    keys: ?[]const u8 = null,
    negative_keys: ?[]const u8 = null,
    mouse_buttons: ?[]const u8 = null,
    pad_buttons: ?[]const u8 = null,
    negative_pad_buttons: ?[]const u8 = null,
    pad_axes: ?[]const u8 = null,
    input_kind: ?api.InputActionKind = null,
    dead_zone: ?f32 = null,
    invert: bool = false,
    /// `--scale` was given (it shares the flag with `ui --scale`, whose field
    /// has a default, so "was it asked for" needs its own bit).
    scale_given: bool = false,
    /// Every positional argument (the strings point into the caller's `args`).
    positionals: [max_positionals][]const u8 = undefined,
    positional_count: usize = 0,
    /// Index into `positionals` where the free arguments start (see `rest`).
    rest_start: usize = 0,
    out: ?[]const u8 = null,
    width: ?u32 = null,
    height: ?u32 = null,
    camera: api.CameraChoice = .game,
    /// `screenshot --camera <name|slot>`: anything that is not `game` or
    /// `editor` names a saved camera view, resolved by the op (so a typo is a
    /// "no camera bookmark called …" rather than a parse error).
    camera_bookmark: ?[]const u8 = null,
    /// `screenshot --debug colliders,triggers`: debug-draw layers over the
    /// picture (`all`, `none`, or a comma list).
    debug_draw: ?api.DebugDraw = null,
    /// `screenshot --view overdraw`: what the picture costs, in its place.
    debug_view: api.DebugView = .none,
    /// `screenshot --path-traced [<samples>]`: follow light's paths.
    path_traced: ?api.PathTraced = null,
    template: Template = .sandbox3d,
    /// `new --example <name>`: a finished example instead of a template.
    example: ?Example = null,
    name: ?[]const u8 = null,
    port: ?u16 = null,
    /// `net host` / `serve` `--ws-port N`: also take WebSocket joiners (a browser page) on N.
    ws_port: ?u16 = null,
    /// `editor --demo`: the scripted conversation instead of the agent host.
    demo: bool = false,
    /// `editor --dangerously-skip-permissions`: every permission prompt
    /// of this editor run is skipped, in a trusted project only — for this
    /// run, never remembered.
    dangerously_skip_permissions: bool = false,
    /// `editor --turbo <policy>`: Turbo mode from the start, under the policy
    /// `turbo/<policy>.json` in this user's config folder (`safe` is built
    /// in): no card comes up and the first message starts a run.
    turbo: ?[]const u8 = null,
    /// `permissions add|deny|rm --all-projects`: the every-project list.
    all_projects: bool = false,
    /// `editor --say TEXT`: submit one turn at startup (dev; caps the agent's turns).
    say: ?[]const u8 = null,
    /// `editor --max-turns N`: the agent's step cap for every turn of this
    /// run, 1 or more (`agentMaxTurns`). A `--say` run without it is capped at
    /// `say_max_turns`; a person chatting has no cap unless they name one.
    max_turns: ?u32 = null,
    /// `editor --agent claude|codex|gemini|antigravity`: which agent CLI hosts the chat
    /// (default: the project's choice, else the last one used, else whichever is installed).
    agent: ?[]const u8 = null,
    /// `agent-model --effort <level>|default`: the reasoning effort to pick.
    effort: ?[]const u8 = null,
    /// `run --headless`: tick the scene with no window (CI, machines with no display).
    headless: bool = false,
    /// `net simulate --host-idle` (state sync): the host's own slot presses
    /// nothing, so a bot plays it.
    host_idle: bool = false,
    /// `net join --bot`: press a seeded random walk (`--seed`) instead of the
    /// keys (net/bot.zig).
    bot: bool = false,
    /// `serve --bind ADDR`: the interface to listen on (every one by default).
    bind: ?[]const u8 = null,
    /// `serve --max-players N`: the slots a server hands out (1 … 16).
    max_players: ?u8 = null,
    /// `build --single-file`: also write the whole bundle as one executable.
    single_file: bool = false,
    /// `build --web`: the browser build instead of a folder bundle — the page, the web
    /// game module and game.tar in `<out>/<Name>-web/`, zipped for itch.io.
    web: bool = false,
    /// `build --web --wasm <path>`: the web game module to ship; null finds it
    /// (`ZIGAME_WEB_WASM`, then `web/zigame.wasm` beside this zigame's folder).
    wasm: ?[]const u8 = null,
    /// `runtimes bundle --signed`: the `zigame/` folder an earlier `bundle` left,
    /// whose program was signed since, to be zipped again as it is.
    signed: ?[]const u8 = null,
    /// `build --mac-app`: also write `<Name>.app` + `make_dmg.sh` next to the bundle.
    mac_app: bool = false,
    /// `build --targz`: also write `<Name>-linux-x86_64.tar.gz` + the AppImage recipe.
    targz: bool = false,
    /// `build --installer`: also write the Inno Setup script + `build-installer.cmd`.
    installer: bool = false,
    /// `build --target <os-arch>`: package for that platform with its pinned
    /// runtime (`runtimes.zig`); null is this machine.
    target: ?runtimes.Target = null,
    /// `update sign-engines --replaced 1.0.1/macos-aarch64`: the released
    /// programs that were replaced after the list published before was made,
    /// comma-separated and each checked here.
    replaced: ?[]const u8 = null,
    /// `publish-workflow --targets windows-x86_64,linux-x86_64`: the platforms
    /// to build, comma-separated and each checked here; null is every pinned one.
    targets: ?[]const u8 = null,
    /// `build --deb`: also write `<package>_<version>_<arch>.deb`.
    deb: bool = false,
    /// `build --update <base-url>`: also publish `<out>/<Name>-update/latest.json`
    /// (`update.zig`, docs/PACKAGING.md → "Updates"). Null means no update was asked for.
    update_url: ?[]const u8 = null,
    /// `build --new-update-key`: write `.zigame/update-key.secret` and print the
    /// public key; the build itself does not run (`manifest_sign.zig`).
    new_update_key: bool = false,
    /// `run --seconds N`: stop after N simulated seconds (tests); null runs on.
    seconds: ?f64 = null,
    /// `sound --volume V`: linear gain of the one-shot (null keeps the op's 1);
    /// `music --volume V`: the track's peak level.
    volume: ?f32 = null,
    /// `music --key K`: `C`, `F#`, `Bb minor`, `D dorian` (null: the mood's).
    music_key: ?[]const u8 = null,
    /// `music --tempo N`: beats a minute, 40 … 240.
    tempo: ?f32 = null,
    /// `music --bars N`: the loop's length, 1 … 64.
    bars: ?u32 = null,
    /// `music --intro N`: bars of intro before the loop, 0 … 4.
    intro_bars: ?u32 = null,
    /// `music --instruments melody,bass,…`: exactly the ones that play.
    instruments: ?[]const u8 = null,
    /// `music --lead W`: the melody's wave.
    lead: ?[]const u8 = null,
    /// `/make_sound … --preview`: play it in the editor instead of saving it.
    preview: bool = false,
    /// `sound --pitch P`: speed and pitch ratio (null keeps the op's 1).
    pitch: ?f32 = null,
    /// `sound --bus B`: which mix group (null keeps the op's `sfx`).
    bus: ?[]const u8 = null,
    /// `rumble --low L`: the heavy motor, 0 … 1 (null keeps the op's 0.5).
    low: ?f32 = null,
    /// `--radius R`: metres, above 0 (a `planet` edit or region).
    radius: ?f32 = null,
    /// `rumble --high H`: the light motor, 0 … 1 (null keeps the op's 0.5).
    high: ?f32 = null,
    /// `rumble <dir> <pattern>`: a pattern by its name, `--strength S` of it.
    pattern: ?[]const u8 = null,
    /// `rumble --left L --right R`: the triggers' motors, 0 … 1.
    left: ?f32 = null,
    right: ?f32 = null,
    /// `rumble --pad N`: one controller, counted from 1 (null is player 1).
    pad: ?u8 = null,
    /// `rumble --player N`: that player's controllers (null is player 1's).
    /// `net told --player N`: that player alone (null is all of them).
    player: ?u8 = null,

    // ─── Networking (docs/NETWORKING.md) ─────────────────────────────────

    /// `net simulate|host|join`.
    net_action: ?NetAction = null,
    /// `net simulate --peers N`: sessions in the simulated game, 2 … 16 (8 in lockstep and rollback).
    peers: ?u8 = null,
    /// `net … --model lockstep|rollback|state_sync`; a `net join` without it
    /// plays the host's.
    net_model: ?api.NetModel = null,
    /// `net simulate --latency MS`: one-way delay of the simulated wire.
    latency_ms: ?u32 = null,
    /// `net simulate --jitter MS`.
    jitter_ms: ?u32 = null,
    /// `net simulate --loss P`: datagrams lost, 0 … 100.
    loss_percent: ?f32 = null,
    /// `net simulate --seed N`: the network's randomness and the input scripts.
    seed: ?u64 = null,
    /// `net simulate --shots N`: the host's last judged blows to list, 0 to 32.
    shots: ?u32 = null,
    /// `net host --players N`: start once this many have joined (2 … 16; 8 in lockstep and rollback).
    players: ?u8 = null,
    /// `net host|join --delay N`: the input delay in ticks (null: adaptive).
    delay: ?u32 = null,

    // ─── The harness (docs/TESTING.md) ───────────────────────────────────

    /// `test --filter X`: only cases whose name or file contains this.
    filter: ?[]const u8 = null,
    /// Include the fresh reviewer's questions.
    questions: bool = false,
    /// `--json`: machine-readable output (CI, an agent parsing the result).
    json: bool = false,
    /// `test --junit <path>`: also write a JUnit XML report there.
    junit: ?[]const u8 = null,
    /// `test --update-golden`: rewrite golden PNGs instead of comparing.
    update_golden: bool = false,
    /// `test` and `check --no-pictures`: nothing draws, so a test that asks about a
    /// picture is skipped. A photo that a script takes is taken all the same.
    no_pictures: bool = false,
    /// `test --no-new-golden`: a golden that is not there yet is not made, and
    /// its test is skipped (what `check` starts its helpers with).
    no_new_golden: bool = false,
    /// `test --no-native`: neither build nor load the project's native code,
    /// trusted or not (what `ops/test_children.zig` starts its helpers with).
    no_native: bool = false,
    /// `events --kind K`: one event kind.
    kind: ?[]const u8 = null,
    /// `events --since N`: only events from frame N on.
    since: ?u64 = null,
    /// `events --entity N`: only events about one entity. `net told --entity N`: that one.
    entity: ?u32 = null,
    /// `events --max N`: how many events to print. `net told --max N`: how many things.
    max: ?u32 = null,
    /// `bench --frames N`: how many frames to measure.
    frames: ?u32 = null,
    /// `perf --frame N`: the one frame to open.
    frame: ?u64 = null,
    /// `perf --memory`: what holds the memory, not what takes the time.
    memory: bool = false,
    /// `bench --scene S`: which scene to measure.
    scene: ?[]const u8 = null,
    /// `bench --compare`: fail on a regression against the baseline
    /// (`--baseline <file>`, else bench/baseline.json).
    compare: bool = false,
    /// `bench --write-baseline`: record this run as the baseline, with this
    /// machine's identity and the scenario in its header.
    write_baseline: bool = false,
    /// `bench --runs N`: measure N times and keep each timing's best (the
    /// baseline's count when comparing against one that recorded it).
    runs: ?u32 = null,
    /// `bench --reason "why"`: kept in the header `--write-baseline` writes.
    reason: ?[]const u8 = null,
    /// `bench --render WxH`: also render every measured frame offscreen at
    /// that size on a headless GPU (docs/TESTING.md → "Targets").
    render_width: ?u32 = null,
    render_height: ?u32 = null,
    /// `run --record <path>`: write every injected input to a `.replay`.
    record: ?[]const u8 = null,
    /// `run --replay <path>`: play a recorded `.replay` back.
    replay: ?[]const u8 = null,
    /// `run --replay <path> --watch`: play it in the game window, in real
    /// time, instead of re-running it headless.
    watch: bool = false,
    /// `run --until N`: stop after N simulation frames.
    until: ?u64 = null,
    /// `run --digest`: print the state digest of every frame.
    digest: bool = false,
    /// `capture --fps N`: frames of the sequence per second of game time.
    fps: ?u32 = null,
    /// `capture --no-video`: leave ffmpeg out even when it is on PATH.
    no_video: bool = false,
    /// `capture --progress`: a `progress <done>/<total>` line per picture.
    progress: bool = false,
    /// `checkpoint --picture <path|game|editor|view>`: what the History list
    /// shows for it.
    picture: ?[]const u8 = null,
    /// `run --trace <path>`: write every event as a JSON line.
    trace: ?[]const u8 = null,
    /// `bench|run --chrome-trace <path>`: also write every frame, split by
    /// system, as a Chrome trace (docs/TESTING.md → "A timeline").
    chrome_trace: ?[]const u8 = null,
    /// `scene reparent --local`: keep the LOCAL transform (the entity moves).
    local: bool = false,
    /// `scene reparent --index N`: the sibling position it lands at (0 first).
    index: ?u32 = null,

    // ─── Assets (docs/ASSETS.md) ─────────────────────────────────────────

    /// `asset add --kind texture|model|sound|font|hdri`: null lets the extension decide.
    asset_kind: ?api.AssetKindChoice = null,
    /// `asset add --at x,y,z`: where the entity the import makes goes. Null
    /// imports the file and touches nothing.
    at_position: ?[3]f32 = null,
    /// `asset add --onto <id>`: put the asset on an existing entity.
    onto: ?u32 = null,
    /// `asset rm --force`: delete even though something still uses it.
    force: bool = false,
    /// `asset add|fetch --into <folder>`: the folder under assets/ a kit lands in.
    into: ?[]const u8 = null,
    /// `asset add|fetch --kinds model,texture`: the kinds a kit import takes.
    kinds: ?[]const u8 = null,
    /// `asset add|fetch --within <folder>`: one folder inside a kit.
    within: ?[]const u8 = null,
    /// `asset add|fetch --fit-height M`: stand a model M metres tall.
    fit_height: ?f32 = null,
    /// `body make --mass KG`: what the whole body weighs. Null weighs it by its size.
    mass: ?f32 = null,
    /// `asset render --body`: the model's physics body drawn over it.
    with_body: bool = false,
    /// `asset render --clip Walk`: the clip it is drawn playing.
    clip: ?[]const u8 = null,
    /// `tripo <dir> clean --turn D`: turn the model D degrees about the up axis; `copies place` the copy.
    turn_degrees: ?f32 = null,
    /// `asset add|fetch|credit --license L` and the other credit fields
    /// (docs/ASSETS.md -> "Credits and licences").
    license: ?[]const u8 = null,
    author: ?[]const u8 = null,
    source: ?[]const u8 = null,
    title: ?[]const u8 = null,
    attribution: ?[]const u8 = null,
    /// `asset credit --remove`: forget the record.
    remove: bool = false,
    /// `asset credit --refresh`: write CREDITS.md again from credits.json.
    /// `engine ls --refresh`: read the signed list of releases first.
    refresh: bool = false,
    /// `publish-workflow --sign`: the Windows and macOS jobs sign from
    /// repository secrets (D27 as amended 2026-09-27).
    sign: bool = false,

    // ─── The physics kit (docs/PHYSICS.md -> "Active ragdolls") ────────

    /// `scene pose --strength S`: how hard an active ragdoll's joints chase
    /// their pose, 0 to 2.
    strength: ?f32 = null,
    /// `scene pose --balance B`: how hard its pelvis is kept over the feet, 0 to 2.
    balance: ?f32 = null,
    /// `scene pose --limp`: an ordinary ragdoll until `--recover`.
    limp: bool = false,
    recover: bool = false,

    // ─── Bones turned by hand (docs/RENDERING.md) ───────────────────────

    /// `scene bones --release`: every bone turned by hand goes first.
    release: bool = false,
    /// `scene bones --limb NAME`: a limb of its `LimbIk`, that goes on `--to`
    /// fk or ik.
    limb: ?[]const u8 = null,
    /// `scene bones --ease S`: seconds a change takes while a game runs.
    ease: ?f32 = null,
    /// `scene bones --save-as NAME`: keep the pose it stands in.
    save_as: ?[]const u8 = null,

    // ─── Shapes worn by hand (docs/RENDERING.md → "Morph targets") ──────

    /// `scene shapes --only`: every other shape worn by hand goes first.
    only: bool = false,
    /// `scene shapes --instead on|off`: in place of what clips and the file wear.
    instead: ?bool = null,

    // ─── Clips from another model (docs/RENDERING.md) ───────────────────

    /// `asset borrow --bones JSON`, `--turns JSON`: which bone follows which,
    /// and what a bone is turned by on top (`--clips` names the clips).
    bones: ?[]const u8 = null,
    turns: ?[]const u8 = null,
    /// `asset borrow --stride N`: how long its steps are beside the other's.
    stride: ?f32 = null,
    /// `asset borrow --feet on|off`, `--hands on|off`.
    feet: ?bool = null,
    hands: ?bool = null,
    /// `prefab instantiate --standing`: `--at` is a point on a surface; the
    /// instance stands on it.
    standing: bool = false,

    // ─── The UI dump and lint (docs/TESTING.md) ──────────────────────────

    /// `ui --pane shell|chat|preview|drawer|welcome|tour|views|graph`: which subtree to measure. Null
    /// means "not said": `dump` and `lint` then take the whole shell, and
    /// `shots` writes every pane.
    pane: ?UiPane = null,
    /// `ui --scale 1|1.75|2`: physical pixels per logical pixel. The logical
    /// window does not change with it, so two scales describe one layout. Null
    /// means "not said": 1 for `dump` and `lint`, every scale for `shots`.
    scale: ?f32 = null,
    /// `ui --ui-scale 1.25`: the person's interface size on top of `--scale`
    /// (Settings → Appearance, 0.8 to 2). The render target keeps
    /// its physical size, so a bigger interface is a SMALLER logical window —
    /// what a person who turned it up actually lays out in. Null means 1, or,
    /// for a whole-editor run, the sizes the ratchet measures as well.
    ui_scale: ?f32 = null,
    /// `ui --theme standard|high-contrast`.
    ui_theme: UiTheme = .standard,
    /// `ui dump --format tree|json`.
    format: UiFormat = .tree,
    /// `ui --state rest|hover`: whether the pointer is parked over the preview,
    /// which is the difference between measuring its overlay toolbar and not
    /// measuring it at all.
    ui_state: UiState = .rest,
    /// `ui --live`: draw the game's picture in the preview, rendered as the
    /// running editor renders it, instead of "preparing preview…" — what a
    /// screenshot of anything over the picture needs
    /// (`ui_dump.Run.Options.live_preview`).
    ui_live: bool = false,
    /// `ui lint --baseline <file>`: a `tests/ui/lint-baseline.json`-shaped file
    /// of findings that are already known and are somebody ELSE's to fix (the
    /// design system's, in this repository's case). What it lists is reported
    /// apart and does not fail the run, so the command gates the editor's own
    /// files while the rest of the list is still there. Null means "everything
    /// is a failure", which is what a bare `zigame ui lint` should say.
    /// `bench --baseline <file>`: the perf baseline to compare against or
    /// write (docs/TESTING.md); null is the project's
    /// bench/baseline.json.
    baseline: ?[]const u8 = null,

    // ─── Checkpoint history (docs/HISTORY.md) ────────────────────────────
    //
    // `rollback` and `fork switch` take the confirmation card's two answers as
    // REQUIRED flags: the command line has nobody to ask, so it prints the plan
    // and refuses rather than guessing what should happen to a file it is about
    // to delete. Both stay null until named.

    /// `--delete` / `--keep-aside`: what happens to files the target does not have.
    deleted_choice: ?api.DeletedChoice = null,
    /// `--save-first` / `--discard`: what happens to uncommitted changes.
    dirty_choice: ?api.DirtyChoice = null,
    /// `rollback --latest`: roll forward to where the line was before the
    /// rollbacks, instead of back to a checkpoint id.
    latest: bool = false,
    /// `fork new --from <id>`: which checkpoint the branch starts at.
    from: ?[]const u8 = null,
    /// `version save --at <id>`: which checkpoint the tag names.
    at: ?[]const u8 = null,
    /// `history --limit N`: how many checkpoints to read.
    limit: ?usize = null,

    // ─── Transform ───────────────────────────────────────────────────────

    /// `scene move|rotate|scale --absolute`: replace instead of adding. The
    /// default is a delta, because "move it two metres left" is the common ask.
    absolute: bool = false,
    /// `scene move|rotate|scale --space world|local`: which frame the numbers
    /// are in. World is the default — it is what a person pointing at the
    /// screen means, even inside a rotated parent.
    space: api.TransformSpace = .world,
    /// `scene aim --flat`: turn about Y only, so it stays level.
    flat: bool = false,
    /// `scene place --group G`: the rows are `G 1`, `G 2`, …, replacing its last run.
    group: ?[]const u8 = null,
    /// `scene place --clear`: empty the scene first.
    clear: bool = false,

    /// `play-look --sheet`: every picture on one labelled sheet.
    sheet: bool = false,

    /// Positional arguments after the fixed ones: the scene action's arguments, or
    /// `schema`'s optional component name. Borrowed from this invocation.
    pub fn rest(self: *const Invocation) []const []const u8 {
        return self.positionals[self.rest_start..self.positional_count];
    }

    /// **Whether a person hears this command** (docs/AUDIO.md → "Devices"):
    /// `run` with a window (a watched `--replay` too), and `sound`, whose only
    /// job is to be heard. Their session opens the platform's sound device;
    /// `run --headless`, `run --replay` and every other command open none. `ZIGAME_AUDIO` overrides
    /// both ways. (The editor and a packaged game are hosts of their own:
    /// `editor/project_runtime.zig`, `runtime/standalone.zig`.)
    pub fn audible(self: *const Invocation) bool {
        return switch (self.command) {
            .run => !self.headless and (self.replay == null or self.watch),
            .sound => true,
            // A live match with a window is a game a person hears.
            // A server hears nothing and draws nothing.
            .net => !self.headless and self.net_action != null and (self.net_action.? == .host or self.net_action.? == .join),
            else => false,
        };
    }
};

pub const ParseError = error{
    UnknownCommand,
    UnknownOption,
    MissingOptionValue,
    InvalidOptionValue,
    MissingArgument,
    TooManyArguments,
    UnknownSceneAction,
    UnknownVersionAction,
    UnknownForkAction,
    UnknownAsideAction,
    UnknownAssetAction,
    UnknownPrefabAction,
    UnknownScenesAction,
    UnknownUiAction,
    UnknownRuntimesAction,
    UnknownScreenAction,
    UnknownThemeAction,
    UnknownPlanetAction,
    UnknownCopiesAction,
    UnknownWindowAction,
    UnknownPhysicsAction,
    UnknownAudioAction,
    UnknownRenderingAction,
    UnknownPerfAction,
    UnknownNetworkAction,
    UnknownNetAction,
    MissingPort,
    UnknownCrowdAction,
    UnknownClothAction,
    UnknownEffectAction,
    UnknownAnimationAction,
    UnknownNavAction,
    UnknownBodyAction,
    UnknownProgressAction,
    UnknownPlayerAction,
    UnknownMetadataAction,
    UnknownSnapAction,
    UnknownEnvironmentAction,
    UnknownWeatherAction,
    SecondsWithoutWeather,
    UnknownStyleAction,
    UnknownCameraAction,
    UnknownTagsAction,
    UnknownPermissionsAction,
    UnknownStringsAction,
    UnknownSubtitlesAction,
    UnknownFighterAction,
    UnknownTimelineAction,
    UnknownTripoAction,
    UnknownDocsWhat,
    UnknownSigningAction,
    UnknownTrustAction,
    UnknownUpdateAction,
    UnknownEngineAction,
    UnknownUpgradeAction,
    UnknownBehaviourAction,
    UnknownSavesAction,
    UnknownTurboAction,
    UnknownSetupAgent,
    UnknownSetupAction,
    UnknownLanesAction,
    UnknownVarsAction,
    UnknownInputAction,
    UnknownInputKind,
    UnknownPublishAction,
    UnknownBlenderAction,
    UnknownPackagesAction,
    UnknownDriveAction,
};

/// Enough for `zigame asset <dir> add` with a shell glob of a few dozen files.
const max_positionals = 40;
/// So many windows `screen check` looks at in one go.
const max_sizes = 16;

/// `editor --say` caps the hosted agent at this many steps a turn unless the
/// run names its own with `--max-turns` (a dev run costs money).
pub const say_max_turns: u32 = 40;

/// **The hosted agent's step cap for this editor run** (Claude Code's
/// `--max-turns`): what `--max-turns` says, else `say_max_turns` for a
/// `--say` run, else none — a person chatting is never cut off unasked.
pub fn agentMaxTurns(invocation: Invocation) ?u32 {
    if (invocation.max_turns) |steps| return steps;
    if (invocation.say != null) return say_max_turns;
    return null;
}

/// Parse `args` (without the program name).
pub fn parse(args: []const []const u8) ParseError!Invocation {
    if (setupWordsAt(args)) |at| {
        const words = try parseWordsOf(args[0], args[0..at]);
        var invocation = try dispatch(words);
        invocation.setup_words = args[at..];
        return invocation;
    }
    // A bare `zigame --port 0` is the editor.
    const words = try parseWordsOf(if (args.len == 0 or std.mem.startsWith(u8, args[0], "-")) "editor" else args[0], args);
    if (words.command == .help or words.command == .version) return words;
    const invocation = try dispatch(words);
    // A flag of `zigame effect` is no option of any other command.
    if (!invocation.effect.fit(invocation.effect_action)) return error.UnknownOption;
    return invocation;
}

/// Where the words of `zigame agent-setup <agent> <action>` begin that are its own to read;
/// null for every other line, and for one that asks for help.
fn setupWordsAt(args: []const []const u8) ?usize {
    if (args.len < 2 or !std.mem.eql(u8, args[0], "agent-setup")) return null;
    for (args) |arg| if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return null;
    if (std.mem.eql(u8, args[1], "accounts")) return 2;
    if (args.len < 3) return null;
    const action = std.meta.stringToEnum(SetupAction, args[2]) orelse return null;
    return if (action.takesWords()) 3 else null;
}

/// **The words half of `parse`, with no command**: every `--flag` and
/// `--key value` exactly as `zigame` reads them (`applyOption` and its checks —
/// `--at 1,0,2` is three numbers, `--space` is world or local, `--size` is WxH)
/// and every other word kept, in order, in `positionals`. `command` comes back
/// `.help` for `--help` (and `.version` for `--version`); otherwise it is the
/// default `.editor`, and no directory or action field is set.
///
/// This is the parser the editor's `/` commands use for their arguments
/// (`editor/slash_commands.zig`), so a slash command and the command line take
/// the same flags and refuse the same bad values: there is one parser, not two.
pub fn parseWords(args: []const []const u8) ParseError!Invocation {
    return parseWordsOf("", args);
}

/// `parseWords` for a line of `command`, whose old flags are today's.
fn parseWordsOf(command: []const u8, args: []const []const u8) ParseError!Invocation {
    var invocation = Invocation{ .command = .editor, .implicit = true };

    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const renamed = old_commands.flagToday(command, args[index]);
        const typed_value = if (renamed == null) null else valueOf(args[index]);
        const arg = renamed orelse args[index];
        // A Finder launch's process serial number: macOS still passes
        // `-psn_0_<n>` to an app it opens for the first time after Gatekeeper's
        // question. It is not the person's word, and refusing it would close
        // the downloaded editor (or a packaged game) before its window.
        if (std.mem.startsWith(u8, arg, "-psn_")) continue;
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return .{ .command = .help };
        }
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            return .{ .command = .version };
        }
        if (std.mem.eql(u8, arg, "--demo")) {
            invocation.demo = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--dangerously-skip-permissions")) {
            invocation.dangerously_skip_permissions = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--all-projects")) {
            invocation.all_projects = true;
            continue;
        }
        // A flag, not an option: `--headless --seconds 2` must not read
        // "--seconds" as the value of "--headless".
        if (std.mem.eql(u8, arg, "--headless")) {
            invocation.headless = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--bot")) {
            invocation.bot = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--host-idle")) {
            invocation.host_idle = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--single-file")) {
            invocation.single_file = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--web")) {
            invocation.web = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--mac-app")) {
            invocation.mac_app = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--targz")) {
            invocation.targz = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--deb")) {
            invocation.deb = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--installer")) {
            invocation.installer = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--new-update-key")) {
            invocation.new_update_key = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--questions") and std.mem.eql(u8, command, "check-creature")) {
            invocation.questions = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--json")) {
            invocation.json = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--sheet") and !effect_args.sheetHasValue(command, args[index + 1 ..])) {
            invocation.sheet = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--trust")) {
            invocation.trust = true;
            continue;
        }
        if (std.mem.eql(u8, arg, engine_store_start.this_engine_flag)) {
            invocation.this_engine = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--update-golden")) {
            invocation.update_golden = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-pictures")) {
            invocation.no_pictures = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-new-golden")) {
            invocation.no_new_golden = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-native")) {
            invocation.no_native = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--memory")) {
            invocation.memory = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--compare")) {
            invocation.compare = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--write-baseline")) {
            invocation.write_baseline = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--digest")) {
            invocation.digest = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--watch")) {
            invocation.watch = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-video")) {
            invocation.no_video = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--progress")) {
            invocation.progress = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--path-traced")) {
            invocation.path_traced = .{};
            // Behind the folder a number can only say how many.
            const counted = invocation.positional_count > 1 and index + 1 < args.len;
            if (counted and !std.meta.isError(std.fmt.parseInt(i64, args[index + 1], 10))) {
                index += 1;
                try applyOption(&invocation, "path-traced", args[index]);
            }
            continue;
        }
        // `--keep-world` is the default; naming it is allowed so a script can
        // be explicit, and `--local` is how you turn it off.
        if (std.mem.eql(u8, arg, "--keep-world")) {
            invocation.local = false;
            continue;
        }
        if (std.mem.eql(u8, arg, "--local")) {
            invocation.local = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--delete")) {
            invocation.deleted_choice = .delete;
            continue;
        }
        if (std.mem.eql(u8, arg, "--keep-aside")) {
            invocation.deleted_choice = .keep_aside;
            continue;
        }
        if (std.mem.eql(u8, arg, "--save-first")) {
            invocation.dirty_choice = .save_first;
            continue;
        }
        if (std.mem.eql(u8, arg, "--discard")) {
            invocation.dirty_choice = .discard;
            continue;
        }
        if (std.mem.eql(u8, arg, "--latest")) {
            invocation.latest = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--clear")) {
            invocation.clear = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--flat")) {
            invocation.flat = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--absolute")) {
            invocation.absolute = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--force")) {
            invocation.force = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--body")) {
            invocation.with_body = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--remove")) {
            invocation.remove = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--refresh")) {
            invocation.refresh = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--sign")) {
            invocation.sign = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--standing")) {
            invocation.standing = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--invert")) {
            invocation.invert = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--upload")) {
            invocation.upload = true;
            continue;
        }
        if (invocation.effect.takeSwitch(arg)) continue;
        if (std.mem.eql(u8, arg, "--no-upload")) {
            invocation.no_upload = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--background")) {
            invocation.background = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--detail")) {
            invocation.detail = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--live")) {
            invocation.ui_live = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--preview")) {
            invocation.preview = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--limp")) {
            invocation.limp = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--recover")) {
            invocation.recover = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--release")) {
            invocation.release = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--only")) {
            invocation.only = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--plan")) {
            invocation.merge_plan = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--try")) {
            invocation.try_only = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--")) {
            var key = arg[2..];
            var value: ?[]const u8 = null;
            if (std.mem.indexOfScalar(u8, key, '=')) |eq| {
                value = key[eq + 1 ..];
                key = key[0..eq];
            } else if (typed_value) |typed| {
                value = typed;
            } else if (index + 1 < args.len) {
                index += 1;
                value = args[index];
            }
            const text = value orelse return error.MissingOptionValue;
            try applyOption(&invocation, key, old_commands.valueToday(command, key, text));
            continue;
        }
        if (invocation.positional_count == max_positionals) return error.TooManyArguments;
        invocation.positionals[invocation.positional_count] = arg;
        invocation.positional_count += 1;
    }
    return invocation;
}

/// `x` of `--key=x`.
fn valueOf(arg: []const u8) ?[]const u8 {
    return arg[(std.mem.indexOfScalar(u8, arg, '=') orelse return null) + 1 ..];
}

/// The command half of `parse`: the first positional names the command, and
/// its directory, action and arity are read from the rest.
fn dispatch(words: Invocation) ParseError!Invocation {
    var invocation = words;
    old_commands.commandToday(invocation.positionals[0..invocation.positional_count]);
    const found = invocation.positionals[0..invocation.positional_count];
    invocation.rest_start = found.len;
    if (found.len == 0) return invocation;
    invocation.implicit = false;
    invocation.command = commandFromName(found[0]) orelse return error.UnknownCommand;
    // `zigame version` prints the engine version; `zigame version [dir]
    // save|list|delete` is the named-versions command. Having any argument at
    // all is what tells them apart, and neither can be mistaken for the other.
    if (invocation.command == .version and found.len > 1) invocation.command = .version_history;

    switch (invocation.command) {
        .help, .version => {},
        .editor => {
            if (found.len > 2) return error.TooManyArguments;
            if (found.len == 2) invocation.dir = found[1];
        },
        .sound, .eval, .lua => {
            if (found.len < 3) return error.MissingArgument;
            if (found.len > 3) return error.TooManyArguments;
            invocation.dir = found[1];
            invocation.rest_start = 2;
        },
        .play_look => {
            // The folder, then a word for each moment (`api.parseMoment`).
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            invocation.rest_start = 2;
        },
        .rumble => {
            // `zigame rumble <dir> [pattern]`.
            if (found.len < 2) return error.MissingArgument;
            if (found.len > 3) return error.TooManyArguments;
            invocation.dir = found[1];
            if (found.len == 3) invocation.pattern = found[2];
        },
        .new, .run, .build, .check, .screenshot, .capture, .mcp, .undo, .redo, .update_check, .bench, .events, .trail, .publish_workflow, .agent_files, .native => {
            if (found.len < 2) return error.MissingArgument;
            if (found.len > 2) return error.TooManyArguments;
            invocation.dir = found[1];
        },
        .agent_model => {
            // `zigame agent-model <dir> [model]`.
            if (found.len < 2) return error.MissingArgument;
            if (found.len > 3) return error.TooManyArguments;
            invocation.dir = found[1];
            invocation.rest_start = 2;
        },
        .@"test" => {
            // `zigame test <dir> [tests-dir]`.
            if (found.len < 2) return error.MissingArgument;
            if (found.len > 3) return error.TooManyArguments;
            invocation.dir = found[1];
            invocation.rest_start = 2;
        },
        // `zigame snapshot <dir> <name>|ls` and `zigame replay <dir> ls`: a
        // directory and one word, which is either the snapshot's name or the
        // action. The runner reads that word.
        .snapshot, .replay => {
            if (found.len < 3) return error.MissingArgument;
            if (found.len > 3) return error.TooManyArguments;
            invocation.dir = found[1];
            invocation.rest_start = 2;
        },
        .schema => {
            if (found.len < 2) return error.MissingArgument;
            if (found.len > 3) return error.TooManyArguments;
            invocation.dir = found[1];
            invocation.rest_start = 2;
        },
        .check_creature => {
            const expected: usize = if (invocation.entity == null) 3 else 2;
            if (found.len < expected) return error.MissingArgument;
            if (found.len > expected) return error.TooManyArguments;
            invocation.dir = found[1];
            invocation.rest_start = 2;
        },
        // The question is the rest of the line, quoted or not.
        .how_to => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            invocation.rest_start = 2;
        },
        .checkpoint => {
            if (found.len < 3) return error.MissingArgument;
            if (found.len > 3) return error.TooManyArguments;
            invocation.dir = found[1];
            invocation.rest_start = 2;
        },
        // ─── Checkpoint history ──────────────────────────────────────────
        .history, .start_history => {
            // The folder is optional: the project you are standing in is the
            // common case.
            if (found.len > 2) return error.TooManyArguments;
            if (found.len == 2) invocation.dir = found[1];
        },
        .rollback => {
            // `<dir>` is required here and nowhere else in this group: without
            // an action keyword, `zigame rollback ffa9c72` could not be told
            // from `zigame rollback ./mygame`, and guessing is exactly what
            // this command must not do.
            if (found.len < 2) return error.MissingArgument;
            if (found.len > 3) return error.TooManyArguments;
            invocation.dir = found[1];
            invocation.rest_start = 2;
            if (found.len == 2 and !invocation.latest) return error.MissingArgument;
            if (found.len == 3 and invocation.latest) return error.TooManyArguments;
        },
        .version_history => {
            const action_at = try actionIndex(VersionAction, found, error.UnknownVersionAction);
            if (action_at == 2) invocation.dir = found[1];
            const action = std.meta.stringToEnum(VersionAction, found[action_at]).?;
            invocation.version_action = action;
            invocation.rest_start = action_at + 1;
            try checkArity(found.len - invocation.rest_start, switch (action) {
                .list => .{ .min = 0, .max = 0 },
                .save, .delete => .{ .min = 1, .max = 1 },
            });
        },
        .fork => {
            const action_at = try actionIndex(ForkAction, found, error.UnknownForkAction);
            if (action_at == 2) invocation.dir = found[1];
            const action = std.meta.stringToEnum(ForkAction, found[action_at]).?;
            invocation.fork_action = action;
            invocation.rest_start = action_at + 1;
            try checkArity(found.len - invocation.rest_start, switch (action) {
                .list => .{ .min = 0, .max = 0 },
                .new, .@"switch", .main => .{ .min = 1, .max = 1 },
                .compare => .{ .min = 2, .max = 2 },
            });
        },
        .aside => {
            const action_at = try actionIndex(AsideAction, found, error.UnknownAsideAction);
            if (action_at == 2) invocation.dir = found[1];
            const action = std.meta.stringToEnum(AsideAction, found[action_at]).?;
            invocation.aside_action = action;
            invocation.rest_start = action_at + 1;
            try checkArity(found.len - invocation.rest_start, switch (action) {
                .list => .{ .min = 0, .max = 0 },
                .restore, .delete => .{ .min = 1, .max = 1 },
            });
        },
        .asset => {
            // `zigame asset <dir> <action> [args]`: the directory is required
            // (an import writes into a project, and guessing which is not
            // something this command may do).
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(AssetAction, found[2]) orelse return error.UnknownAssetAction;
            invocation.asset_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .rm, .fetch => .{ .min = 1, .max = 1 },
                // One model file, `assets/x.glb[#Node]`.
                .render => .{ .min = 1, .max = 1 },
                // `<model> [<from>]`; the rest are flags.
                .borrow => .{ .min = 1, .max = 2 },
                // Several files, folders and archives: one kit import.
                .add => .{ .min = 1, .max = max_positionals },
                // No path with `--refresh`.
                .credit => .{ .min = 0, .max = 1 },
            });
        },
        // `zigame prefab <dir> <action> [id|path]`.
        .prefab => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(PrefabAction, found[2]) orelse return error.UnknownPrefabAction;
            invocation.prefab_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .make, .instantiate, .apply, .revert => .{ .min = 1, .max = 1 },
            });
        },
        // `zigame scenes <dir> <action> [paths]`.
        .scenes => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(ScenesAction, found[2]) orelse return error.UnknownScenesAction;
            invocation.scenes_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .new, .start, .rm => .{ .min = 1, .max = 1 },
                .duplicate, .rename => .{ .min = 2, .max = 2 },
            });
        },
        // `zigame vars <dir> <action> [name] [value]`.
        .vars => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(VarsAction, found[2]) orelse return error.UnknownVarsAction;
            invocation.vars_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .set, .add => .{ .min = 2, .max = 2 },
            });
        },
        // `zigame input <dir> <action> [name]`.
        .input => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(InputAction, found[2]) orelse return error.UnknownInputAction;
            invocation.input_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                // `set <action> ['{"trigger":"hold"}']`: the rest of its row.
                .set => .{ .min = 1, .max = 2 },
                .rm => .{ .min = 1, .max = 1 },
                // `context <name> [priority=N] [on] [alone] [menus] | rm`.
                .context => .{ .min = 1, .max = 5 },
                // `haptics on|off`: the one word is checked by the runner.
                .haptics, .lost_controller, .drop_in => .{ .min = 1, .max = 1 },
                // `rumble <name> <low,high,seconds[,left,right]>… | rm`.
                .rumble => .{ .min = 2, .max = 1 + rumble_patterns.max_beats },
                // `lights off | 2b7bff ff4030 …`, a colour a player.
                .lights => .{ .min = 1, .max = 8 },
                .players => .{ .min = 1, .max = 1 },
                .join => .{ .min = 1, .max = 1 },
                // `hands off | p1_ p2_[=Name] …`, `join_actions default | a b …`.
                .hands => .{ .min = 1, .max = 4 },
                .join_actions => .{ .min = 1, .max = 8 },
                // `controls all | Horizontal jump …`, commas or spaces between.
                .controls => .{ .min = 1, .max = max_positionals },
                .controllers => .{ .min = 0, .max = 0 },
            });
        },
        .screen => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(ScreenAction, found[2]) orelse return error.UnknownScreenAction;
            invocation.screen_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                // The screen's name is optional: with none, the one that is up.
                .layout => .{ .min = 0, .max = 1 },
                // With none, every screen the game has.
                .check => .{ .min = 0, .max = 1 },
            });
        },
        // `zigame timeline <dir> ls | show <name> [second|list] | …`.
        .timeline => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(TimelineAction, found[2]) orelse return error.UnknownTimelineAction;
            invocation.timeline_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .fields => .{ .min = 0, .max = 1 },
                .show => .{ .min = 1, .max = 2 },
                .play => .{ .min = 1, .max = 1 },
                .strip => .{ .min = 1, .max = max_positionals },
                .shots, .rm => .{ .min = 2, .max = max_positionals },
                .set, .add => .{ .min = 3, .max = max_positionals },
            });
        },
        // `zigame planet <dir> stats | regenerate <id> | dig|fill|smooth <id>`.
        .planet => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(PlanetAction, found[2]) orelse return error.UnknownPlanetAction;
            invocation.planet_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .stats => .{ .min = 0, .max = 0 },
                .regenerate, .dig, .fill, .smooth => .{ .min = 1, .max = 1 },
            });
        },
        // `zigame copies <dir> ls | place | remove <id>`.
        .copies => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            invocation.copies_action = std.meta.stringToEnum(CopiesAction, found[2]) orelse return error.UnknownCopiesAction;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, .{ .min = 1, .max = 1 });
        },
        .window => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(WindowAction, found[2]) orelse return error.UnknownWindowAction;
            invocation.window_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .set => .{ .min = 1, .max = 1 },
            });
        },
        .physics => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(PhysicsAction, found[2]) orelse return error.UnknownPhysicsAction;
            invocation.physics_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .set => .{ .min = 1, .max = 1 },
            });
        },
        .audio => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(AudioAction, found[2]) orelse return error.UnknownAudioAction;
            invocation.audio_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .set => .{ .min = 1, .max = 1 },
            });
        },
        .rendering => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(RenderingAction, found[2]) orelse return error.UnknownRenderingAction;
            invocation.rendering_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .set => .{ .min = 1, .max = 1 },
            });
        },
        .perf => {
            if (found.len < 2) return error.MissingArgument;
            invocation.dir = found[1];
            if (found.len == 2) return invocation;
            const action = std.meta.stringToEnum(PerfAction, found[2]) orelse return error.UnknownPerfAction;
            invocation.perf_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .set => .{ .min = 1, .max = 1 },
            });
        },
        .network => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(NetworkAction, found[2]) orelse return error.UnknownNetworkAction;
            invocation.network_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .set => .{ .min = 1, .max = 1 },
            });
        },
        .crowd => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(CrowdAction, found[2]) orelse return error.UnknownCrowdAction;
            invocation.crowd_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, .{ .min = 0, .max = 0 });
        },
        .cloth => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(ClothAction, found[2]) orelse return error.UnknownClothAction;
            invocation.cloth_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, .{ .min = 0, .max = 0 });
        },
        .animation => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(AnimationAction, found[2]) orelse return error.UnknownAnimationAction;
            invocation.animation_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, .{ .min = 1, .max = 1 });
        },
        // `zigame body <dir> <action> <model>`.
        .body => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            invocation.body_action = std.meta.stringToEnum(BodyAction, found[2]) orelse return error.UnknownBodyAction;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, .{ .min = 1, .max = 1 });
        },
        .limbs, .ragdolls => {
            if (found.len < 2) return error.MissingArgument;
            invocation.dir = found[1];
            invocation.rest_start = 2;
            try checkArity(found.len - 2, .{ .min = 0, .max = 0 });
        },
        .nav => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(NavAction, found[2]) orelse return error.UnknownNavAction;
            invocation.nav_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .report => .{ .min = 0, .max = 0 },
                .route => .{ .min = 2, .max = 2 },
            });
        },
        .progress => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(ProgressAction, found[2]) orelse return error.UnknownProgressAction;
            invocation.progress_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, .{ .min = 0, .max = 0 });
        },
        // `zigame player <dir> <action> …`; each also takes `player=N`.
        .player => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(PlayerAction, found[2]) orelse return error.UnknownPlayerAction;
            invocation.player_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 1 },
                // `set look.mouse 1.5`, `once Sprint on`.
                .set, .once => .{ .min = 2, .max = 3 },
                // `bind Jump J [swap|take|both] [slot=2]`.
                .bind => .{ .min = 2, .max = 5 },
                // `clear Jump keyboard|pad [slot=2]`.
                .clear => .{ .min = 2, .max = 4 },
                // `reset [controls|options|<control>]`.
                .reset => .{ .min = 0, .max = 2 },
            });
        },
        .metadata => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(MetadataAction, found[2]) orelse return error.UnknownMetadataAction;
            invocation.metadata_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .set => .{ .min = 1, .max = 1 },
            });
        },
        .camera => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(CameraAction, found[2]) orelse return error.UnknownCameraAction;
            invocation.camera_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .set, .rm => .{ .min = 1, .max = 1 },
            });
        },
        .tags => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(TagsAction, found[2]) orelse return error.UnknownTagsAction;
            invocation.tags_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .set => .{ .min = 2, .max = 2 },
            });
        },
        .net => {
            // The action first, the project second: `net simulate <dir>`,
            // `net host <dir>`, `net join <dir> <host:port>`; `serve <dir>`
            // is `net serve <dir>`.
            if (std.mem.eql(u8, found[0], "serve")) {
                if (found.len < 2) return error.MissingArgument;
                invocation.net_action = .serve;
                invocation.dir = found[1];
                invocation.rest_start = 2;
                try checkArity(found.len - 2, .{ .min = 0, .max = 0 });
                return invocation;
            }
            if (found.len < 3) return error.MissingArgument;
            const action = std.meta.stringToEnum(NetAction, found[1]) orelse return error.UnknownNetAction;
            invocation.net_action = action;
            invocation.dir = found[2];
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .simulate, .host, .serve, .told => .{ .min = 0, .max = 0 },
                .join => .{ .min = 1, .max = 1 },
            });
            if (action == .join and !net_address.namesPort(found[3])) return error.MissingPort;
        },
        .permissions => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(PermissionsAction, found[2]) orelse return error.UnknownPermissionsAction;
            invocation.permissions_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls, .reset => .{ .min = 0, .max = 0 },
                .rm, .add, .deny, .bypass => .{ .min = 1, .max = 1 },
            });
        },
        .snap => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(SnapAction, found[2]) orelse return error.UnknownSnapAction;
            invocation.snap_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .set => .{ .min = 1, .max = 1 },
            });
        },
        .environment => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(EnvironmentAction, found[2]) orelse return error.UnknownEnvironmentAction;
            invocation.environment_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .set, .preset => .{ .min = 1, .max = 1 },
            });
        },
        .weather => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(WeatherAction, found[2]) orelse return error.UnknownWeatherAction;
            invocation.weather_action = action;
            // The seconds of a change, and `ls` changes nothing.
            if (action == .ls and invocation.in_seconds != null) return error.SecondsWithoutWeather;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .set => .{ .min = 1, .max = 1 },
            });
        },
        .style => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(StyleAction, found[2]) orelse return error.UnknownStyleAction;
            invocation.style_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .set => .{ .min = 1, .max = 1 },
            });
        },
        .theme => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(ThemeAction, found[2]) orelse return error.UnknownThemeAction;
            invocation.theme_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .set => .{ .min = 1, .max = 1 },
                // `add` and up to one name per bundled face.
                .fonts => .{ .min = 0, .max = 16 },
            });
        },
        // `zigame publish <dir> [ls|set <json>|plan|upload [version]|connect]`.
        .publish => {
            if (found.len < 2) return error.MissingArgument;
            invocation.dir = found[1];
            invocation.rest_start = 2;
            if (found.len == 2) return invocation;
            const action = std.meta.stringToEnum(PublishAction, found[2]) orelse return error.UnknownPublishAction;
            invocation.publish_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls, .plan, .connect => .{ .min = 0, .max = 0 },
                .set => .{ .min = 1, .max = 1 },
                .upload => .{ .min = 0, .max = 1 },
            });
        },
        // `zigame add [dir] <url>`: with one word it is the URL and the
        // project is the current directory, as the roadmap spells it.
        .add => {
            if (found.len < 2) return error.MissingArgument;
            if (found.len > 3) return error.TooManyArguments;
            if (found.len == 3) invocation.dir = found[1];
            invocation.rest_start = found.len - 1;
        },
        // `zigame packages [dir] ls|add|update|rm [name|url]`.
        .packages => {
            const action_at = try actionIndex(PackagesAction, found, error.UnknownPackagesAction);
            if (action_at == 2) invocation.dir = found[1];
            const action = std.meta.stringToEnum(PackagesAction, found[action_at]).?;
            invocation.packages_action = action;
            invocation.rest_start = action_at + 1;
            try checkArity(found.len - invocation.rest_start, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .add, .update, .rm => .{ .min = 1, .max = 1 },
            });
        },
        // `zigame tool <dir> ls` or `zigame tool <dir> <name> [json]`: the
        // name `ls` is the list (a project tool may not be called that).
        .tool => {
            if (found.len < 3) return error.MissingArgument;
            if (found.len > 4) return error.TooManyArguments;
            invocation.dir = found[1];
            invocation.rest_start = 2;
        },
        .blender => {
            // `zigame blender <dir> status|setup | run [script.py] | stage <stage> <file>
            // | stages [stage] | render <file>
            // | export <file> | check mesh|rig|animation <file>`.
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(BlenderAction, found[2]) orelse return error.UnknownBlenderAction;
            invocation.blender_action = action;
            invocation.rest_start = 3;
            switch (action) {
                .status, .setup => try checkArity(found.len - 3, .{ .min = 0, .max = 0 }),
                .run => try checkArity(found.len - 3, .{ .min = 0, .max = 1 }),
                .stage => try checkArity(found.len - 3, .{ .min = 2, .max = 2 }),
                .stages => try checkArity(found.len - 3, .{ .min = 0, .max = 1 }),
                .render, .@"export" => try checkArity(found.len - 3, .{ .min = 1, .max = 1 }),
                .check => {
                    try checkArity(found.len - 3, .{ .min = 2, .max = 2 });
                    invocation.blender_check = std.meta.stringToEnum(BlenderCheckKind, found[3]) orelse return error.UnknownBlenderAction;
                    invocation.rest_start = 4;
                },
            }
        },
        .strings => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(StringsAction, found[2]) orelse return error.UnknownStringsAction;
            invocation.strings_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .set => .{ .min = 2, .max = 2 },
                .rm => .{ .min = 1, .max = 1 },
            });
        },
        // `zigame colorblind <dir> <picture.png> [see=deutan] [helped] [out=seen.png]`.
        .colorblind => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            invocation.rest_start = 2;
            try checkArity(found.len - 2, .{ .min = 1, .max = 4 });
        },
        .subtitles => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(SubtitlesAction, found[2]) orelse return error.UnknownSubtitlesAction;
            invocation.subtitles_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                // `set <sound> <words> [speaker=Mira] [at=2.4] [seconds=3]`.
                .set => .{ .min = 2, .max = 5 },
                // `rm <sound> [at=2.4]`, `rm speaker=Mira`.
                .rm => .{ .min = 1, .max = 2 },
                // `speaker <name> [#ffd37a] [name="The guard"]`.
                .speaker => .{ .min = 1, .max = 3 },
                .place => .{ .min = 1, .max = 1 },
            });
        },
        // `zigame sfx <dir> [preset]` and `zigame music <dir> [mood]`: the
        // word is optional (`--from` alone makes a made file again).
        .sfx, .music => {
            if (found.len < 2) return error.MissingArgument;
            if (found.len > 3) return error.TooManyArguments;
            invocation.dir = found[1];
            invocation.rest_start = 2;
        },
        // `zigame texture <dir> <shape> [size]`.
        .texture => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            invocation.rest_start = 2;
            try checkArity(found.len - 2, .{ .min = 1, .max = 2 });
        },
        .effect => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(effect_args.Action, found[2]) orelse return error.UnknownEffectAction;
            invocation.effect_action = action;
            invocation.rest_start = 3;
            const arity = effect_args.arityOf(action);
            try checkArity(found.len - 3, .{ .min = arity.min, .max = arity.max });
        },
        // `zigame vat <dir> <model> [--clips A,B] [--fps N]`, `zigame remove-file <dir> <path>`.
        .vat, .remove_file => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            invocation.rest_start = 2;
            try checkArity(found.len - 2, .{ .min = 1, .max = 1 });
        },
        // `zigame tripo key set|clear|status`: the person's own key, no
        // project; `zigame tripo <dir> <action> …`: a job's steps.
        .tripo => {
            if (found.len < 3) return error.MissingArgument;
            invocation.rest_start = 3;
            if (std.mem.eql(u8, found[1], "key")) {
                invocation.tripo_key_action = std.meta.stringToEnum(TripoKeyAction, found[2]) orelse return error.UnknownTripoAction;
                try checkArity(found.len - 3, .{ .min = 0, .max = 0 });
            } else {
                invocation.dir = found[1];
                const action = std.meta.stringToEnum(TripoAction, found[2]) orelse return error.UnknownTripoAction;
                invocation.tripo_action = action;
                try checkArity(found.len - 3, switch (action) {
                    .check, .generate => .{ .min = 2, .max = 5 },
                    .poll, .download, .clean, .import => .{ .min = 1, .max = 1 },
                    .jobs => .{ .min = 0, .max = 0 },
                    .budget => .{ .min = 0, .max = 1 },
                });
            }
        },
        // `zigame drive <file> <action> [words]`: the file a running
        // editor wrote, then one driver tool.
        .drive => {
            if (found.len < 3) return error.MissingArgument;
            invocation.drive_file = found[1];
            const action = std.meta.stringToEnum(DriveAction, found[2]) orelse return error.UnknownDriveAction;
            invocation.drive_action = action;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, switch (action) {
                .status, .stop, .transcript, .dismiss => .{ .min = 0, .max = 0 },
                .answer, .capture => .{ .min = 1, .max = 1 },
                .send, .decide => .{ .min = 1, .max = max_positionals },
            });
        },
        // `zigame fighter <dir> frames <moveset> [--move NAME]`.
        .fighter => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            invocation.fighter_action = std.meta.stringToEnum(FighterAction, found[2]) orelse return error.UnknownFighterAction;
            invocation.rest_start = 3;
            try checkArity(found.len - 3, .{ .min = 1, .max = 1 });
        },
        // `zigame docs <what> [--out file]`: no project, no session — the table
        // is generated from the registry this binary was built with.
        // `zigame signing ls|set <json-object>|test`: no project — the setup is
        // the person's, per machine.
        .signing => {
            if (found.len < 2) return error.MissingArgument;
            const action = std.meta.stringToEnum(SigningAction, found[1]) orelse return error.UnknownSigningAction;
            invocation.signing_action = action;
            invocation.rest_start = 2;
            try checkArity(found.len - 2, switch (action) {
                .ls, .@"test" => .{ .min = 0, .max = 0 },
                .set => .{ .min = 1, .max = 1 },
            });
        },
        // `zigame trust ls | add <dir> | rm <dir>`: this user's trusted list.
        .trust => {
            if (found.len < 2) return error.MissingArgument;
            const action = std.meta.stringToEnum(TrustAction, found[1]) orelse return error.UnknownTrustAction;
            invocation.trust_action = action;
            invocation.rest_start = 2;
            try checkArity(found.len - 2, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .add, .rm => .{ .min = 1, .max = 1 },
            });
        },
        // `zigame update <action>`: no project — zigame's own version.
        .update => {
            if (found.len < 2) return error.MissingArgument;
            const action = std.meta.stringToEnum(UpdateAction, found[1]) orelse return error.UnknownUpdateAction;
            invocation.update_action = action;
            invocation.rest_start = 2;
            try checkArity(found.len - 2, switch (action) {
                .check, .apply, .rollback => .{ .min = 0, .max = 0 },
                // `[stable|pre-release]`: none prints the channel.
                .channel => .{ .min = 0, .max = 1 },
                // `<install folder> [start]`
                .@"finish-msi" => .{ .min = 1, .max = 3 },
                // `<secret key file>`
                .@"new-key" => .{ .min = 1, .max = 1 },
                // `<downloads folder> <version> <secret key file>`
                .sign => .{ .min = 3, .max = 3 },
                // `<pins folder> <out folder> <secret key file>`
                .@"sign-engines" => .{ .min = 3, .max = 3 },
            });
        },
        // `zigame engine [ls [dir]] | fetch <version>`: the person's own
        // store; a folder only says whose version is asked about.
        .engine => {
            const action: EngineAction = if (found.len < 2) .ls else std.meta.stringToEnum(EngineAction, found[1]) orelse return error.UnknownEngineAction;
            invocation.engine_action = action;
            invocation.rest_start = @min(found.len, 2);
            try checkArity(found.len - invocation.rest_start, switch (action) {
                .ls => .{ .min = 0, .max = 1 },
                .fetch, .keep => .{ .min = 1, .max = 1 },
            });
            if (action != .fetch and found.len == 3) invocation.dir = found[2];
        },
        // `zigame upgrade <dir> [action]`: start when no action is named.
        .upgrade => {
            if (found.len < 2) return error.MissingArgument;
            if (found.len > 3) return error.TooManyArguments;
            invocation.dir = found[1];
            invocation.upgrade_action = if (found.len == 3) std.meta.stringToEnum(UpgradeAction, found[2]) orelse return error.UnknownUpgradeAction else .start;
            invocation.rest_start = found.len;
        },
        .behaviour => {
            if (found.len < 2) return error.MissingArgument;
            invocation.dir = found[1];
            const action: BehaviourAction = if (found.len < 3) .ls else std.meta.stringToEnum(BehaviourAction, found[2]) orelse return error.UnknownBehaviourAction;
            invocation.behaviour_action = action;
            invocation.rest_start = @min(found.len, 3);
            try checkArity(found.len - invocation.rest_start, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .on, .off => .{ .min = 1, .max = 1 },
            });
        },
        .saves => {
            if (found.len < 2) return error.MissingArgument;
            invocation.dir = found[1];
            const action: SavesAction = if (found.len < 3) .ls else std.meta.stringToEnum(SavesAction, found[2]) orelse return error.UnknownSavesAction;
            invocation.saves_action = action;
            invocation.rest_start = @min(found.len, 3);
            try checkArity(found.len - invocation.rest_start, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .keep => .{ .min = 1, .max = 1 },
                .check => .{ .min = 0, .max = 1 },
            });
        },
        .lanes => {
            if (found.len < 2) return error.MissingArgument;
            invocation.dir = found[1];
            const action: LanesAction = if (found.len < 3) .ls else std.meta.stringToEnum(LanesAction, found[2]) orelse return error.UnknownLanesAction;
            invocation.lanes_action = action;
            invocation.rest_start = @min(found.len, 3);
            try checkArity(found.len - invocation.rest_start, switch (action) {
                .ls, .keep => .{ .min = 0, .max = 0 },
                .new => .{ .min = 0, .max = 1 },
                .stop, .rm, .merge => .{ .min = 1, .max = 1 },
            });
        },
        .worker => {
            if (found.len < 2) return error.MissingArgument;
            if (found.len > 2) return error.TooManyArguments;
            invocation.dir = found[1];
        },
        .turbo => {
            if (found.len < 2) return error.MissingArgument;
            const action = std.meta.stringToEnum(TurboAction, found[1]) orelse return error.UnknownTurboAction;
            invocation.turbo_action = action;
            invocation.rest_start = 2;
            try checkArity(found.len - 2, switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .check => .{ .min = 1, .max = 1 },
                .log => .{ .min = 0, .max = 1 },
                .new => .{ .min = 1, .max = 1 },
            });
        },
        .docs => {
            if (found.len < 2) return error.MissingArgument;
            if (found.len > 2) return error.TooManyArguments;
            invocation.docs_what = std.meta.stringToEnum(DocsWhat, found[1]) orelse return error.UnknownDocsWhat;
            invocation.rest_start = 2;
        },
        // The words are the question, quoted or not; none asks for everything.
        .features => invocation.rest_start = @min(found.len, 1),
        .agent_setup => {
            invocation.rest_start = @min(found.len, 3);
            if (found.len > 3) return error.TooManyArguments;
            invocation.setup_git = found.len > 1 and std.ascii.eqlIgnoreCase(found[1], "git");
            if (found.len > 1 and std.mem.eql(u8, found[1], "accounts")) {
                invocation.setup_action = .accounts;
            } else if (found.len > 1 and !invocation.setup_git) invocation.setup_agent = setup_report.providerOf(found[1]) orelse return error.UnknownSetupAgent;
            if (found.len > 2) invocation.setup_action = std.meta.stringToEnum(SetupAction, found[2]) orelse return error.UnknownSetupAction;
            // Git has no account, so it takes `install` alone.
            if (invocation.setup_git and invocation.setup_action != null and invocation.setup_action != .install) return error.UnknownSetupAction;
        },
        .doctor => {
            invocation.rest_start = @min(found.len, 1);
            if (found.len > 1) return error.TooManyArguments;
        },
        // `zigame ui <action> <dir>`: the action comes FIRST here, unlike
        // `asset`/`scene`, because "dump this project's chat pane" reads as a
        // verb on a project and there is no third form to confuse it with.
        .runtimes => {
            // `zigame runtimes` alone lists them.
            const action: RuntimesAction = if (found.len < 2) .ls else std.meta.stringToEnum(RuntimesAction, found[1]) orelse return error.UnknownRuntimesAction;
            invocation.runtimes_action = action;
            invocation.rest_start = @min(found.len, 2);
            try checkArity(found.len - invocation.rest_start, switch (action) {
                .ls, .bundle => .{ .min = 0, .max = 0 },
                .fetch, .pin => .{ .min = 1, .max = 1 },
            });
        },
        .ui => {
            if (found.len < 3) return error.MissingArgument;
            if (found.len > 3) return error.TooManyArguments;
            invocation.ui_action = std.meta.stringToEnum(UiAction, found[1]) orelse return error.UnknownUiAction;
            invocation.dir = found[2];
            invocation.rest_start = 3;
        },
        .scene => {
            if (found.len < 3) return error.MissingArgument;
            invocation.dir = found[1];
            const action = std.meta.stringToEnum(SceneAction, found[2]) orelse return error.UnknownSceneAction;
            invocation.scene_action = action;
            invocation.rest_start = 3;
            const arity: struct { min: usize, max: usize } = switch (action) {
                .ls => .{ .min = 0, .max = 0 },
                .get, .rm => .{ .min = 1, .max = 1 },
                .rename => .{ .min = 2, .max = 2 },
                .spawn => .{ .min = 1, .max = 2 },
                .set => .{ .min = 3, .max = 3 },
                .save => .{ .min = 0, .max = 1 },
                .reparent => .{ .min = 2, .max = 2 },
                .duplicate => .{ .min = 1, .max = max_positionals - 3 },
                // `<id[,id...]> <x> <y> <z>`: the ids are one comma-separated
                // argument so the three numbers stay in fixed places.
                .move, .rotate, .scale => .{ .min = 4, .max = 4 },
                // Everything is a flag: --at, --parent, --name.
                .ragdoll => .{ .min = 0, .max = 0 },
                .@"break" => .{ .min = 1, .max = 1 },
                // `<id>`: a Spawner whose burst becomes ordinary entities.
                .unpack => .{ .min = 1, .max = 1 },
                // `<id> [pose-json]`; the dials are flags.
                .pose => .{ .min = 1, .max = 2 },
                // `<id> [bones-json]`; the rest are flags.
                .bones => .{ .min = 1, .max = 2 },
                // `<id> [shapes-json]`, the same way.
                .shapes => .{ .min = 1, .max = 2 },
                // `<id> <x> <y> <z>` or `<id> <target-id>`; `--flat` keeps it level.
                .aim => .{ .min = 2, .max = 4 },
                // `<rows-json>`; the scene, the group and --clear are flags.
                .place => .{ .min = 1, .max = 1 },
                // `<rows-json | rows.json | ->`.
                .edit => .{ .min = 1, .max = 1 },
                // `[<id[,id...]>]`; --filter, --component and --components narrow it.
                .read => .{ .min = 0, .max = 1 },
            };
            const free = found.len - 3;
            if (free < arity.min) return error.MissingArgument;
            if (free > arity.max) return error.TooManyArguments;
        },
    }
    return invocation;
}

const Arity = struct { min: usize, max: usize };

fn checkArity(free: usize, arity: Arity) ParseError!void {
    if (free < arity.min) return error.MissingArgument;
    if (free > arity.max) return error.TooManyArguments;
}

/// Where the action word is in `zigame <cmd> [dir] <action> [args]`: index 1
/// when the first positional after the command IS an action, index 2 when it is
/// a directory. That is the whole rule, and it is why the history commands may
/// be run from inside a project without naming it. (A folder actually called
/// `list` is still reachable as `./list`.)
fn actionIndex(comptime Action: type, found: []const []const u8, comptime unknown: ParseError) ParseError!usize {
    if (found.len < 2) return error.MissingArgument;
    if (std.meta.stringToEnum(Action, found[1]) != null) return 1;
    if (found.len < 3) return unknown;
    if (std.meta.stringToEnum(Action, found[2]) == null) return unknown;
    return 2;
}

/// The command a line names, or null.
pub fn commandFromName(name: []const u8) ?Command {
    // `Command.update_check` cannot come back from `stringToEnum` under its
    // own name — a Zig identifier has no hyphen — so it is mapped by hand.
    if (std.mem.eql(u8, name, "update-check")) return .update_check;
    if (std.mem.eql(u8, name, "publish-workflow")) return .publish_workflow;
    if (std.mem.eql(u8, name, "publish_workflow")) return null;
    if (std.mem.eql(u8, name, "agent-files")) return .agent_files;
    if (std.mem.eql(u8, name, "agent-setup")) return .agent_setup;
    if (std.mem.eql(u8, name, "agent_setup")) return null;
    if (std.mem.eql(u8, name, "play-look")) return .play_look;
    if (std.mem.eql(u8, name, "agent-model")) return .agent_model;
    if (std.mem.eql(u8, name, "agent_model")) return null;
    if (std.mem.eql(u8, name, "check-creature")) return .check_creature;
    if (std.mem.eql(u8, name, "check_creature")) return null;
    if (std.mem.eql(u8, name, "how-to")) return .how_to;
    if (std.mem.eql(u8, name, "how_to")) return null;
    if (std.mem.eql(u8, name, "start-history")) return .start_history;
    if (std.mem.eql(u8, name, "start_history")) return null;
    if (std.mem.eql(u8, name, "remove-file")) return .remove_file;
    if (std.mem.eql(u8, name, "remove_file")) return null;
    if (std.mem.eql(u8, name, "agent_files")) return null;
    if (std.mem.eql(u8, name, "play_look")) return null;
    // `zigame serve <dir>` is `zigame net serve <dir>`.
    if (std.mem.eql(u8, name, "serve")) return .net;
    // `version_history` is reached as `zigame version <...>`, never by its own
    // enum name — the identifier exists so the two meanings of "version" can be
    // told apart inside the runner.
    if (std.mem.eql(u8, name, "version_history")) return null;
    return std.meta.stringToEnum(Command, name);
}

fn applyOption(invocation: *Invocation, key: []const u8, value: []const u8) ParseError!void {
    if (std.mem.eql(u8, key, "out")) {
        invocation.out = value;
    } else if (std.mem.eql(u8, key, "language")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.language = value;
    } else if (std.mem.eql(u8, key, "size")) {
        const sep = std.mem.indexOfScalar(u8, value, 'x') orelse return error.InvalidOptionValue;
        invocation.width = std.fmt.parseInt(u32, value[0..sep], 10) catch return error.InvalidOptionValue;
        invocation.height = std.fmt.parseInt(u32, value[sep + 1 ..], 10) catch return error.InvalidOptionValue;
        if (invocation.width.? == 0 or invocation.height.? == 0) return error.InvalidOptionValue;
        if (invocation.size_count == max_sizes) return error.InvalidOptionValue;
        invocation.sizes[invocation.size_count] = .{ invocation.width.?, invocation.height.? };
        invocation.size_count += 1;
    } else if (std.mem.eql(u8, key, "render")) {
        const sep = std.mem.indexOfScalar(u8, value, 'x') orelse return error.InvalidOptionValue;
        const width = std.fmt.parseInt(u32, value[0..sep], 10) catch return error.InvalidOptionValue;
        const height = std.fmt.parseInt(u32, value[sep + 1 ..], 10) catch return error.InvalidOptionValue;
        if (width == 0 or height == 0 or width > 8192 or height > 8192) return error.InvalidOptionValue;
        invocation.render_width = width;
        invocation.render_height = height;
    } else if (std.mem.eql(u8, key, "camera")) {
        if (value.len == 0) return error.InvalidOptionValue;
        if (std.meta.stringToEnum(api.CameraChoice, value)) |choice| {
            invocation.camera = choice;
            invocation.camera_bookmark = null;
        } else {
            invocation.camera_bookmark = value;
        }
    } else if (std.mem.eql(u8, key, "debug")) {
        invocation.debug_draw = api.DebugDraw.parse(value, null) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "view")) {
        invocation.debug_view = api.DebugView.parse(value) orelse return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "path-traced")) {
        const samples = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
        if (samples == 0 or samples > api.PathTraced.most_samples) return error.InvalidOptionValue;
        invocation.path_traced = .{ .samples = samples };
    } else if (std.mem.eql(u8, key, "template")) {
        invocation.template = std.meta.stringToEnum(Template, value) orelse return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "example")) {
        invocation.example = std.meta.stringToEnum(Example, value) orelse return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "name")) {
        invocation.name = value;
    } else if (std.mem.eql(u8, key, "clips")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.clips = value;
    } else if (std.mem.eql(u8, key, "clip")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.clip = value;
    } else if (std.mem.eql(u8, key, "move")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.move = value;
    } else if (std.mem.eql(u8, key, "wasm")) {
        invocation.wasm = value;
    } else if (std.mem.eql(u8, key, "signed")) {
        invocation.signed = value;
    } else if (std.mem.eql(u8, key, "turbo")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.turbo = value;
    } else if (std.mem.eql(u8, key, "driver")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.driver = value;
    } else if (std.mem.eql(u8, key, "bind")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.bind = value;
    } else if (std.mem.eql(u8, key, "max-players")) {
        const max = std.fmt.parseInt(u8, value, 10) catch return error.InvalidOptionValue;
        if (max < 1 or max > 16) return error.InvalidOptionValue;
        invocation.max_players = max;
    } else if (std.mem.eql(u8, key, "port")) {
        invocation.port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "ws-port")) {
        invocation.ws_port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "agent")) {
        // Only the CLIs the editor offers.
        const provider = std.meta.stringToEnum(agent_api.Provider, value) orelse return error.InvalidOptionValue;
        if (!agent_api.isOffered(provider)) return error.InvalidOptionValue;
        invocation.agent = value;
    } else if (std.mem.eql(u8, key, "effort")) {
        // `agent-model --effort`: one lowercase word, or `default`.
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.effort = value;
    } else if (std.mem.eql(u8, key, "say")) {
        invocation.say = value;
    } else if (std.mem.eql(u8, key, "max-turns")) {
        const steps = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
        if (steps == 0) return error.InvalidOptionValue;
        invocation.max_turns = steps;
    } else if (std.mem.eql(u8, key, "volume")) {
        invocation.volume = try gainValue(value, .{ .zero_allowed = true });
    } else if (std.mem.eql(u8, key, "key")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.music_key = value;
    } else if (std.mem.eql(u8, key, "tempo")) {
        const tempo = std.fmt.parseFloat(f32, value) catch return error.InvalidOptionValue;
        if (!std.math.isFinite(tempo) or tempo <= 0) return error.InvalidOptionValue;
        invocation.tempo = tempo;
    } else if (std.mem.eql(u8, key, "bars")) {
        invocation.bars = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "intro")) {
        invocation.intro_bars = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "instruments")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.instruments = value;
    } else if (std.mem.eql(u8, key, "lead")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.lead = value;
    } else if (std.mem.eql(u8, key, "pitch")) {
        invocation.pitch = try gainValue(value, .{ .zero_allowed = false });
    } else if (std.mem.eql(u8, key, "strength")) {
        invocation.strength = try dialValue(value);
    } else if (std.mem.eql(u8, key, "balance")) {
        invocation.balance = try dialValue(value);
    } else if (std.mem.eql(u8, key, "bus")) {
        invocation.bus = value;
    } else if (std.mem.eql(u8, key, "radius")) {
        invocation.radius = try metresValue(value);
    } else if (std.mem.eql(u8, key, "left")) {
        invocation.left = try unitValue(value);
    } else if (std.mem.eql(u8, key, "right")) {
        invocation.right = try unitValue(value);
    } else if (std.mem.eql(u8, key, "low")) {
        invocation.low = try unitValue(value);
    } else if (std.mem.eql(u8, key, "high")) {
        invocation.high = try unitValue(value);
    } else if (std.mem.eql(u8, key, "pad")) {
        const pad = std.fmt.parseInt(u8, value, 10) catch return error.InvalidOptionValue;
        if (pad < 1 or pad > 8) return error.InvalidOptionValue;
        invocation.pad = pad;
    } else if (std.mem.eql(u8, key, "player")) {
        const player = std.fmt.parseInt(u8, value, 10) catch return error.InvalidOptionValue;
        if (player < 1 or player > 16) return error.InvalidOptionValue;
        invocation.player = player;
    } else if (std.mem.eql(u8, key, "peers")) {
        const peers = std.fmt.parseInt(u8, value, 10) catch return error.InvalidOptionValue;
        if (peers < 2 or peers > 16) return error.InvalidOptionValue;
        invocation.peers = peers;
    } else if (std.mem.eql(u8, key, "players")) {
        const players = std.fmt.parseInt(u8, value, 10) catch return error.InvalidOptionValue;
        if (players < 2 or players > 16) return error.InvalidOptionValue;
        invocation.players = players;
    } else if (std.mem.eql(u8, key, "model")) {
        invocation.net_model = std.meta.stringToEnum(api.NetModel, value) orelse return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "latency")) {
        invocation.latency_ms = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "jitter")) {
        invocation.jitter_ms = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "loss")) {
        const loss = std.fmt.parseFloat(f32, value) catch return error.InvalidOptionValue;
        if (!(loss >= 0 and loss <= 100)) return error.InvalidOptionValue;
        invocation.loss_percent = loss;
    } else if (std.mem.eql(u8, key, "seed")) {
        invocation.seed = std.fmt.parseInt(u64, value, 0) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "shots")) {
        const shots = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
        if (shots > 32) return error.InvalidOptionValue;
        invocation.shots = shots;
    } else if (std.mem.eql(u8, key, "delay")) {
        const delay = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
        if (delay == 0 or delay > 60) return error.InvalidOptionValue;
        invocation.delay = delay;
    } else if (std.mem.eql(u8, key, "update")) {
        invocation.update_url = value;
    } else if (std.mem.eql(u8, key, "targets")) {
        var keys = std.mem.splitScalar(u8, value, ',');
        while (keys.next()) |key_text| {
            if (runtimes.Target.parse(std.mem.trim(u8, key_text, " ")) == null) return error.InvalidOptionValue;
        }
        invocation.targets = value;
    } else if (std.mem.eql(u8, key, "replaced")) {
        var programs = std.mem.splitScalar(u8, value, ',');
        while (programs.next()) |program| if (engine_list_publish.named(program) == null) return error.InvalidOptionValue;
        invocation.replaced = value;
    } else if (std.mem.eql(u8, key, "target")) {
        invocation.target = runtimes.Target.parse(value) orelse return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "bump")) {
        // A bump by name, or the version itself.
        if (std.meta.stringToEnum(api.PublishBump, value)) |how| {
            invocation.bump = how;
            invocation.release_version = null;
        } else if (@import("../project/metadata_settings.zig").validVersion(value) and value.len > 0) {
            invocation.release_version = value;
        } else return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "butler")) {
        invocation.butler = value;
    } else if (std.mem.eql(u8, key, "stage")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.stage = value;
    } else if (std.mem.eql(u8, key, "params")) {
        invocation.params = value;
    } else if (std.mem.eql(u8, key, "spawn")) {
        invocation.spawn = value;
    } else if (std.mem.eql(u8, key, "file")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.file = value;
    } else if (std.mem.eql(u8, key, "views")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.views = value;
    } else if (std.mem.eql(u8, key, "to")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.to = value;
    } else if (std.mem.eql(u8, key, "limb")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.limb = value;
    } else if (std.mem.eql(u8, key, "bones")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.bones = value;
    } else if (std.mem.eql(u8, key, "turns")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.turns = value;
    } else if (std.mem.eql(u8, key, "stride")) {
        const stride = std.fmt.parseFloat(f32, value) catch return error.InvalidOptionValue;
        if (!(stride >= 0 and stride <= 1000)) return error.InvalidOptionValue;
        invocation.stride = stride;
    } else if (std.mem.eql(u8, key, "feet") or std.mem.eql(u8, key, "hands")) {
        const on = if (std.mem.eql(u8, value, "on")) true else if (std.mem.eql(u8, value, "off")) false else return error.InvalidOptionValue;
        if (key[0] == 'f') invocation.feet = on else invocation.hands = on;
    } else if (std.mem.eql(u8, key, "save-as")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.save_as = value;
    } else if (std.mem.eql(u8, key, "ease")) {
        const seconds = std.fmt.parseFloat(f32, value) catch return error.InvalidOptionValue;
        if (!(seconds >= 0 and seconds <= 60)) return error.InvalidOptionValue;
        invocation.ease = seconds;
    } else if (std.mem.eql(u8, key, "object")) {
        invocation.object = value;
    } else if (std.mem.eql(u8, key, "rev")) {
        if (value.len == 0 or value[0] == '-') return error.InvalidOptionValue;
        invocation.rev = value;
    } else if (std.mem.eql(u8, key, "filter")) {
        invocation.filter = value;
    } else if (std.mem.eql(u8, key, "instead")) {
        invocation.instead = if (std.mem.eql(u8, value, "on")) true else if (std.mem.eql(u8, value, "off")) false else return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "junit")) {
        invocation.junit = value;
    } else if (std.mem.eql(u8, key, "kind")) {
        // `events --kind <event kind>` and `asset add --kind texture|model|
        // sound|font` share the word; both are stored and each command reads
        // the one it means (`asset add` refuses a `kind` that is not an asset
        // kind, so a typo is never silently "auto").
        invocation.kind = value;
        invocation.asset_kind = std.meta.stringToEnum(api.AssetKindChoice, value);
        // …and `input set --kind digital|axis` is the third reader of the word.
        invocation.input_kind = std.meta.stringToEnum(api.InputActionKind, value);
    } else if (std.mem.eql(u8, key, "keys")) {
        invocation.keys = value;
    } else if (std.mem.eql(u8, key, "negative-keys")) {
        invocation.negative_keys = value;
    } else if (std.mem.eql(u8, key, "mouse")) {
        invocation.mouse_buttons = value;
    } else if (std.mem.eql(u8, key, "buttons")) {
        invocation.pad_buttons = value;
    } else if (std.mem.eql(u8, key, "negative-buttons")) {
        invocation.negative_pad_buttons = value;
    } else if (std.mem.eql(u8, key, "axes")) {
        invocation.pad_axes = value;
    } else if (std.mem.eql(u8, key, "dead-zone")) {
        invocation.dead_zone = std.fmt.parseFloat(f32, value) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "scene")) {
        invocation.scene = value;
    } else if (std.mem.eql(u8, key, "index")) {
        invocation.index = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "record")) {
        invocation.record = value;
    } else if (std.mem.eql(u8, key, "replay")) {
        invocation.replay = value;
    } else if (std.mem.eql(u8, key, "picture")) {
        invocation.picture = value;
    } else if (std.mem.eql(u8, key, "fps")) {
        invocation.fps = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
        if (invocation.fps.? == 0 or invocation.fps.? > 240) return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "trace")) {
        invocation.trace = value;
    } else if (std.mem.eql(u8, key, "chrome-trace")) {
        invocation.chrome_trace = value;
    } else if (std.mem.eql(u8, key, "space")) {
        invocation.space = std.meta.stringToEnum(api.TransformSpace, value) orelse return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "from")) {
        invocation.from = value;
    } else if (std.mem.eql(u8, key, "at")) {
        // `--at x,y,z` places an imported asset; `--at <id>` names the
        // checkpoint a version tags. They are told apart by shape — a
        // checkpoint id has no commas — so one flag serves both commands.
        if (std.mem.indexOfScalar(u8, value, ',') == null) {
            invocation.at = value;
        } else {
            invocation.at_position = try vec3Value(value);
        }
    } else if (std.mem.eql(u8, key, "pane")) {
        invocation.pane = std.meta.stringToEnum(UiPane, value) orelse return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "format")) {
        invocation.format = std.meta.stringToEnum(UiFormat, value) orelse return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "baseline")) {
        invocation.baseline = value;
    } else if (std.mem.eql(u8, key, "state")) {
        invocation.ui_state = std.meta.stringToEnum(UiState, value) orelse return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "ui-scale")) {
        // The interface size, as a factor like `--scale` (1.25 is 125 %),
        // within the Settings sheet's own range.
        const number = std.fmt.parseFloat(f32, value) catch return error.InvalidOptionValue;
        if (!std.math.isFinite(number) or number < 0.8 or number > 2) return error.InvalidOptionValue;
        invocation.ui_scale = number;
    } else if (std.mem.eql(u8, key, "theme")) {
        invocation.ui_theme = if (std.mem.eql(u8, value, "high-contrast"))
            .high_contrast
        else
            std.meta.stringToEnum(UiTheme, value) orelse return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "scale")) {
        // `ui --scale 1.75` (a display scale) and `input set --scale 0.5` (an
        // axis multiplier) share the word; each command reads the one it means,
        // and `scale_given` is how `input set` tells "0.5" from "not asked".
        const number = std.fmt.parseFloat(f32, value) catch return error.InvalidOptionValue;
        if (!(number > 0) or !std.math.isFinite(number) or number > 8) return error.InvalidOptionValue;
        invocation.scale = number;
        invocation.scale_given = true;
    } else if (std.mem.eql(u8, key, "parent")) {
        invocation.parent = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "components")) {
        invocation.components = value;
    } else if (std.mem.eql(u8, key, "component")) {
        invocation.component = value;
    } else if (std.mem.eql(u8, key, "field")) {
        invocation.field = value;
    } else if (std.mem.eql(u8, key, "onto")) {
        invocation.onto = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "into")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.into = value;
    } else if (std.mem.eql(u8, key, "kinds")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.kinds = value;
    } else if (std.mem.eql(u8, key, "within")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.within = value;
    } else if (std.mem.eql(u8, key, "fit-height")) {
        invocation.fit_height = try metresValue(value);
    } else if (std.mem.eql(u8, key, "mass")) {
        invocation.mass = try metresValue(value);
    } else if (std.mem.eql(u8, key, "turn")) {
        const degrees = std.fmt.parseFloat(f32, value) catch return error.InvalidOptionValue;
        if (!std.math.isFinite(degrees)) return error.InvalidOptionValue;
        invocation.turn_degrees = degrees;
    } else if (std.mem.eql(u8, key, "license") or std.mem.eql(u8, key, "licence")) {
        invocation.license = value;
    } else if (std.mem.eql(u8, key, "author")) {
        invocation.author = value;
    } else if (std.mem.eql(u8, key, "source")) {
        invocation.source = value;
    } else if (std.mem.eql(u8, key, "title")) {
        invocation.title = value;
    } else if (std.mem.eql(u8, key, "attribution")) {
        invocation.attribution = value;
    } else if (std.mem.eql(u8, key, "agent-id")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.agent_id = value;
    } else if (std.mem.eql(u8, key, "label")) {
        invocation.label = value;
    } else if (std.mem.eql(u8, key, "take")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.merge_take = value;
    } else if (std.mem.eql(u8, key, "files")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.merge_files = value;
    } else if (std.mem.eql(u8, key, "entities")) {
        if (value.len == 0) return error.InvalidOptionValue;
        invocation.merge_entities = value;
    } else if (std.mem.eql(u8, key, "max-kept")) {
        invocation.max_kept = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "limit")) {
        invocation.limit = std.fmt.parseInt(usize, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "since")) {
        invocation.since = std.fmt.parseInt(u64, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "entity")) {
        invocation.entity = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "max")) {
        invocation.max = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "frames")) {
        invocation.frames = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "frame")) {
        invocation.frame = std.fmt.parseInt(u64, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "runs")) {
        const runs = std.fmt.parseInt(u32, value, 10) catch return error.InvalidOptionValue;
        if (runs == 0 or runs > api.max_bench_runs) return error.InvalidOptionValue;
        invocation.runs = runs;
    } else if (std.mem.eql(u8, key, "group")) {
        invocation.group = value;
    } else if (std.mem.eql(u8, key, "reason")) {
        invocation.reason = value;
    } else if (std.mem.eql(u8, key, "until")) {
        invocation.until = std.fmt.parseInt(u64, value, 10) catch return error.InvalidOptionValue;
    } else if (std.mem.eql(u8, key, "seconds")) {
        const seconds = std.fmt.parseFloat(f64, value) catch return error.InvalidOptionValue;
        if (!(seconds > 0) or !std.math.isFinite(seconds)) return error.InvalidOptionValue;
        invocation.seconds = seconds;
    } else if (std.mem.eql(u8, key, "in")) {
        const seconds = std.fmt.parseFloat(f64, value) catch return error.InvalidOptionValue;
        if (!(seconds >= 0 and seconds <= 3600)) return error.InvalidOptionValue;
        invocation.in_seconds = seconds;
    } else if (!try invocation.nav.take(key, value) and !try invocation.effect.take(key, value)) {
        return error.UnknownOption;
    }
}

/// `x,y,z` as three finite numbers.
pub fn vec3Value(value: []const u8) ParseError![3]f32 {
    var out: [3]f32 = undefined;
    var parts = std.mem.splitScalar(u8, value, ',');
    for (&out) |*lane| {
        const text = parts.next() orelse return error.InvalidOptionValue;
        const number = std.fmt.parseFloat(f32, std.mem.trim(u8, text, " ")) catch return error.InvalidOptionValue;
        if (!std.math.isFinite(number)) return error.InvalidOptionValue;
        lane.* = number;
    }
    if (parts.next() != null) return error.InvalidOptionValue;
    return out;
}

/// A finite gain or ratio from the command line. `zero_allowed` separates a
/// volume (silence is a legal request) from a pitch (0 is not a speed).
fn gainValue(value: []const u8, options: struct { zero_allowed: bool }) ParseError!f32 {
    const number = std.fmt.parseFloat(f32, value) catch return error.InvalidOptionValue;
    if (!std.math.isFinite(number)) return error.InvalidOptionValue;
    if (number < 0 or (number == 0 and !options.zero_allowed)) return error.InvalidOptionValue;
    return number;
}

/// A length or a weight from the command line: a finite number above 0.
fn metresValue(value: []const u8) ParseError!f32 {
    const number = std.fmt.parseFloat(f32, value) catch return error.InvalidOptionValue;
    if (!(number > 0) or !std.math.isFinite(number)) return error.InvalidOptionValue;
    return number;
}

/// An active ragdoll's dial from the command line (`--strength`,
/// `--balance`): a finite number from 0 to 2.
fn dialValue(value: []const u8) ParseError!f32 {
    const number = std.fmt.parseFloat(f32, value) catch return error.InvalidOptionValue;
    if (!(number >= 0 and number <= 2)) return error.InvalidOptionValue;
    return number;
}

/// A motor strength from the command line: a finite number from 0 to 1.
fn unitValue(value: []const u8) ParseError!f32 {
    const number = std.fmt.parseFloat(f32, value) catch return error.InvalidOptionValue;
    if (!(number >= 0 and number <= 1)) return error.InvalidOptionValue;
    return number;
}

/// One line of the usage text: its syntax and either the matching MCP tool (whose
/// description is reused) or its own text. Public so the project's generated
/// agent guide can name a tool's command-line door from this same table
/// (`project/agent_recipes.zig`).
pub const UsageLine = struct {
    /// The command line, with `<placeholders>` and `[options]`.
    syntax: []const u8,
    /// The MCP tool this line is the door of, when it is one.
    tool: ?[]const u8 = null,
    /// Its own description, when it is not a tool's.
    text: ?[]const u8 = null,
    /// What its commands and its flags were called before, each with what it is
    /// called now (`old_commands.zig` has an example): both keep working.
    old_commands: []const OldWord = &.{},
    old_flags: []const OldWord = &.{},

    pub fn description(comptime self: UsageLine) []const u8 {
        if (self.text) |text| return text;
        return toolDescription(self.tool.?);
    }
};

/// What `--agent` takes.
const agent_names = agent_api.offeredNames("", "|");

/// Every line of `zigame --help`, in the order it prints them.
pub const usage_lines = [_]UsageLine{
    .{ .syntax = "zigame [editor] [dir] [--port N] [--agent " ++ agent_names ++ "] [--demo] [--say TEXT] [--max-turns N] [--driver FILE] [--dangerously-skip-permissions] [--turbo POLICY]", .text = "Open the editor on a project (default: the current directory) hosting an agent CLI (Claude Code, Codex, Gemini CLI or Antigravity CLI; --agent picks one, else the last used here, else the project's choice, else the first of them installed, Google's two last); a folder that is not a project opens the welcome sheet (recent projects, new project, open folder). --demo plays the scripted conversation, --say submits one turn at startup (dev; each turn of the run is capped at 40 agent steps), --max-turns N sets that cap for this run (Claude Code). --driver FILE opens the editor's driver (D45): a second MCP server on 127.0.0.1, for your own tools rather than the agent, that answers only a fresh token; its port, token and pid go to FILE (created 0600, outside the project, removed when the editor closes). Nothing listens without it. --dangerously-skip-permissions skips every permission prompt for this run, in a trusted project only (D49): the chat says so in red the whole time. --turbo POLICY turns Turbo mode on from the start: no one at the keyboard, the policy turbo/POLICY.json in your own config folder (safe is built in) answers every prompt, the agent decides its own questions, and the first message (--say's too) starts a run held to the policy's limits; a policy that does not load leaves it off and sends nothing." },
    .{ .syntax = "zigame drive <file> status | transcript [--since N] [--detail] | send <text> | answer <json> | decide approve|deny [note] | stop | capture <png> | dismiss", .text = "Drive a running editor that was started with --driver <file>: one driver tool per call, its answer printed. status: the agent, its turn and any open card; transcript: the chat from entry N on (whole texts with --detail); send: the words as typed into the composer and sent (slash commands too; refused while a turn runs); answer: the open question card, one answer per question (a label, its number, a list, or {\"pick\":…,\"words\":…}); decide: the open approval or plan card; stop: interrupt the turn; capture: a PNG of the editor window; dismiss: close the first-run tour over the chat, as Esc does. It clicks what you would click; it is not an ops command and the agent has no such tool." },
    .{ .syntax = "zigame new <dir> [--template empty|sandbox3d|platformer|top_down_2d|platformer_game | --example mushroom_forest|sky_climb|afterimage|seedworld|swarmfall|knockabout] [--name X]", .text = "Create a project from a template, git init and make the first commit. --example makes a copy of one of the finished example games instead (docs/TEMPLATES.md)." },
    .{ .syntax = "zigame run <dir> [--headless] [--seconds N] [--size WxH] [--language <tag>] [--record out.replay] [--replay in.replay [--watch]] [--until N] [--digest] [--trace out.jsonl] [--chrome-trace out.json]", .text = "Play the default scene in its own window using project.json window settings. --size overrides the saved dimensions for this run. --language plays it in one of its languages whatever the player chose (long: its own lines, longer). WASD and arrow keys reach scripts; Esc opens a configured pause menu, otherwise it quits. The close button quits. --headless ticks with no window until Ctrl+C; --seconds N stops after N simulated seconds. --record writes input to a .replay file, --replay plays one back (headless, in a second session), --replay with --watch plays it in the window in real time and prints the same final digest, --until N stops at frame N, --digest prints each frame's state digest, --trace writes every game event as a JSON line, and --chrome-trace writes every frame split by system as a Chrome trace (open it in ui.perfetto.dev). Every 5 s a window logs its pacing line: frame intervals (p50/p95/p99/max), the steps each frame ran, and how far the motion strayed. An output path is absolute, or relative to the project." },
    .{ .syntax = "zigame build <dir> [--out <path>] [--name X] [--target windows-x86_64|linux-x86_64|macos-aarch64] [--single-file] [--mac-app] [--targz] [--installer] [--deb] [--update <base-url>] [--new-update-key] [--web [--wasm <path>]]", .text = "Package the project into a folder someone can double-click: <out>/<Name>/ (default <dir>/dist/<Name>) holds a copy of this executable, the game/ folder and zigame-launch.json. --target packages for another platform instead: its pinned zigame runtime is downloaded once into the per-user cache, verified by size and sha256, and the bundle goes to <out>/<target>/<Name>/ (`zigame runtimes`). --single-file also writes <out>/<Name>-single/<Name>.exe: the same bundle inside one executable, unpacked next to the user's other games the first time it runs. --mac-app writes <Name>.app + make_dmg.sh, --targz the Linux tarball + AppImage recipe, --installer the Inno Setup script + build-installer.cmd, each from a bundle for ITS platform (another platform's goes to <out>/<target>/ around its pinned runtime) and finished by hdiutil, appimagetool or ISCC when that tool is installed (ZIGAME_ISCC/ZIGAME_HDIUTIL/ZIGAME_APPIMAGETOOL, PATH, its install folder); a missing tool is named with where to get it. --deb writes a Debian package installing under /opt/<package> with a menu entry, from a bundle with a Linux launcher (built on Linux, or with --target linux-x86_64). --update <base-url> also writes <out>/<Name>-update/latest.json (Ed25519-signed; it needs .zigame/update-key.secret and an https:// base URL, and refuses the build without either) naming the single-file exe or, without --single-file, a fresh .tar.gz of the bundle; the launch file gains \"version\" and \"update\" so the built game checks <base-url>/latest.json on its own (docs/PACKAGING.md -> \"Updates\"). --new-update-key writes that secret and prints its public key, without building anything. --web builds for the browser instead (on its own, no other target): <out>/<Name>-web/ holds index.html, the page's scripts, zigame.wasm (the web game module: --wasm <path>, else ZIGAME_WEB_WASM, else web/zigame.wasm beside this zigame's folder, which `zig build web` makes) and game.tar (the project), and <out>/<Name>-web.zip is that folder with index.html at its root, for itch.io's HTML5 upload. A project with native code (src/root.zig) is built only once the folder is trusted (--trust, or the question at the terminal): its library goes into game/.native/ for the bundle's platform, and --web links it into zigame.wasm with the pinned Zig and the engine archive libzigame-web.a beside the module (`zig build web` makes both), else the one this engine pins (downloaded once, size and sha256 checked). Refuses a project that fails `zigame check` (docs/PACKAGING.md, docs/WEB.md -> \"Native code\")." },
    .{ .syntax = "zigame check <dir> [--no-pictures]", .tool = "check" },
    .{ .syntax = "zigame agent-files <dir> [--json]", .tool = "write_agent_files" },
    .{ .syntax = "zigame agent-model <dir> [<model>|default] [--effort <level>|default] [--agent " ++ agent_names ++ "]", .tool = "set_agent_model" },
    .{ .syntax = "zigame native <dir> [--force] [--json]", .tool = "build_native" },
    .{ .syntax = "zigame blender <dir> status [--json]", .tool = "blender_status" },
    .{ .syntax = "zigame blender <dir> setup [--force] [--json]", .text = "Set up Blender for you (D36): find one on this machine (PATH, Program Files, Steam, zigame's own tools folder), or download the pinned LTS from blender.org, check its SHA-256 against the one blender.org publishes and this engine pins, unpack it into zigame's per-user tools folder (never onto PATH, no administrator rights), then write and enable zigame's add-on in Blender's user scripts. --force installs even when one is found. The person's command: there is no MCP tool for it, and the chat's /blender card is the same thing." },
    .{ .syntax = "zigame blender <dir> run [script.py] --file art/<name>.blend [--stage <name>] [--params <json-object>] [--background] [--json]", .tool = "blender_run" },
    .{ .syntax = "zigame blender <dir> stage <stage> art/<name>.blend [--params <json-object>] [--spawn <json>] [--json]", .tool = "blender_stage" },
    .{ .syntax = "zigame blender <dir> stages [stage] [--json]", .tool = "blender_stages" },
    .{ .syntax = "zigame blender <dir> render art/<name>.blend [--views front,three_quarter,turntable] [--size WxH] [--object <name>] [--json]", .tool = "blender_render" },
    .{ .syntax = "zigame blender <dir> export art/<name>.blend [--to assets/<path>.glb] [--object <name>] [--json]", .tool = "blender_export" },
    .{ .syntax = "zigame blender <dir> check mesh art/<name>.blend [--object <name>] [--params <json-object>] [--json]", .tool = "art_check_mesh" },
    .{ .syntax = "zigame blender <dir> check rig art/<name>.blend [--object <name>] [--params <json-object>] [--json]", .tool = "art_check_rig" },
    .{ .syntax = "zigame blender <dir> check animation art/<name>.blend [--object <name>] [--params <json-object>] [--json]", .tool = "art_check_animation" },
    .{ .syntax = "zigame tripo key set|clear|status", .text = "Your own Tripo account (D44), never in a project and never a tool: `set` reads the API key from the terminal (not shown) and keeps it beside signing.json (~/.config/zigame/tripo.json, %APPDATA%\\zigame\\tripo.json; yours alone); `status` says whether one is set, never what it is; `clear` deletes it (docs/ASSETS.md -> \"Tripo\")." },
    .{ .syntax = "zigame tripo <dir> check <preset> <picture> [<picture> …] [--name JOB]", .tool = "tripo_check" },
    .{ .syntax = "zigame tripo <dir> generate <preset> <picture> [<picture> …] [--name JOB]", .text = "Send the pictures to Tripo on your key and spend its credits: prints the plan (what is sent, the preset's options, the credits it is expected to cost, the budget left), then asks you to type yes at the terminal. A preset: prop (one picture), character or character_part (one picture is a four-view sheet; two to four are front, left, back, right). Writes art/tripo/<job>/job.json." },
    .{ .syntax = "zigame tripo <dir> poll <job>", .tool = "tripo_poll" },
    .{ .syntax = "zigame tripo <dir> download <job>", .tool = "tripo_download" },
    .{ .syntax = "zigame tripo <dir> clean <job> [--fit-height M] [--turn DEGREES]", .tool = "tripo_clean" },
    .{ .syntax = "zigame tripo <dir> import <job> [--into F] [--fit-height M]", .tool = "tripo_import" },
    .{ .syntax = "zigame tripo <dir> jobs", .tool = "tripo_jobs" },
    .{ .syntax = "zigame tripo <dir> budget [credits]", .text = "The project's cap on Tripo credits (art/tripo/budget.json; 500 until you name one): alone it prints the cap and what the jobs have spent and hold; with a number it sets it. Yours alone: no tool can raise it, and tripo_generate refuses a job past it." },
    .{ .syntax = "zigame publish <dir> [--bump none|patch|minor|major|<version>] [--upload] [--butler <path>] [--json]", .text = "Build a release (docs/PACKAGING.md -> \"Publishing from the editor\"): bump project.json's version, prepend the changelog of checkpoint captions since the last release to CHANGELOG.md, make ONE `edit: Release <version>` checkpoint, build every target in project.json publish.targets into <dir>/dist/releases/<version>/ (the Windows single .exe with the icon and version, a .zip for a share, for the web target the browser build zipped with index.html at its root for itch.io's HTML5 player (its channel is html5; the web game module is found like `zigame build --web` finds it), the signed latest.json when publish.update_url and the update key are set), and tag it v<version> (what GitHub and `zigame publish-workflow`'s workflow build on). Prints every artefact with its size and sha256. --upload then pushes each target's build to the itch.io page in publish.itch with butler (found on PATH or ZIGAME_BUTLER, logged in with `butler login`); nothing is ever uploaded without it." },
    .{ .syntax = "zigame publish <dir> ls|set <json-object>|plan|upload [version]|connect", .text = "ls prints the publish settings with their defaults; set patches them (targets, itch, channels, update_url; null resets a field); plan says what a publish would do and what would refuse it, and whether butler is ready; upload pushes an already built release (default: the current version) to itch.io and prints each channel's build number; connect installs butler when none is found (from itch.io's broth, its signature or checksum checked, into zigame's per-user tools folder, never onto PATH) and runs `butler login` in this terminal — upload and connect are the person's commands, with no MCP tool." },
    .{ .syntax = "zigame screenshot <dir> [--out p] [--size WxH] [--camera game|editor|<bookmark>] [--debug colliders,triggers,...|all] [--view overdraw|lights|detail|shadows|textures|hidden] [--path-traced [<samples>]]", .tool = "screenshot" },
    .{ .syntax = "zigame play-look <dir> \"90 up:hold\" \"jump until=landed\" ... [--size WxH] [--sheet] [--out p] [--json]", .tool = "play_look" },
    .{ .syntax = "zigame capture <dir> [--out p.png|folder|clip.mp4|clip.avi] [--size WxH] [--camera game|editor|<bookmark>] [--replay r.replay] [--fps N] [--until N] [--no-video] [--progress]", .text = "Photo mode and capture (docs/RENDERING.md -> \"Capture\"): one frame of the default scene at any size (3840x2160 unless --size says) to a PNG at full resolution, never scaled. With --replay the recording is re-run in a second session at its fixed step and every frame (every second one at --fps 30) is rendered, at the project's own render scale, into the --out folder as frame_00001.png, frame_00002.png, ... — deterministic: the frames' digests are the replay's — and, when ffmpeg is on PATH, joined into capture.mp4 at --fps (report \"no ffmpeg\" otherwise; --no-video skips it). With --replay and an --out ending in .avi or .mp4 the recording becomes that one video, with sound (1280x720 unless --size says, 30 a second unless --fps does): the .avi is written by the engine itself, the .mp4 by ffmpeg when it is on PATH, else an .avi is left in its place; --progress prints how far it is. An output path is absolute, or relative to the project. Exit 1 when the replay diverges." },
    .{ .syntax = "zigame sound <dir> <clip> [--volume V] [--pitch P] [--bus B] [--seconds N]", .tool = "play_sound" },
    .{ .syntax = "zigame net simulate <dir> [--peers N] [--players N] [--host-idle] [--model lockstep|rollback|state_sync] [--latency MS] [--jitter MS] [--loss P] [--seconds N] [--seed N] [--shots N] [--json]", .tool = "net_simulate" },
    .{ .syntax = "zigame net told <dir> [--player N] [--entity ID] [--max N] [--seconds N]", .tool = "who_is_told" },
    .{ .syntax = "zigame net host <dir> [--port N] [--ws-port N] [--model lockstep|rollback|state_sync] [--players N] [--delay N] [--headless] [--seconds N]", .text = "Host a match of this project over UDP on this machine (docs/NETWORKING.md): the window (or --headless) waits until --players (2) have joined, then the game runs in lockstep, or what --model names (rollback; or state sync: the host simulates, the clients draw its snapshots and predict their own players); a joiner plays the host's model, so a join line or link names none. --port picks the port (4242; 0 for any free one). It prints what the others type to join: this machine's own address and that port. --ws-port N also takes WebSocket joiners on TCP port N in the same match (a browser page opened with ?join=ws://<host>:N, or zigame net join ws://<host>:N; 0 for any free one; the ws:// address is printed); plain ws:// only, so an https page needs a proxy that ends the TLS in front (wss://). --seconds N ends it after N seconds. Sends datagrams to the peers that joined and to nobody else (docs/PRIVACY.md)." },
    .{ .syntax = "zigame net join <dir> <host:port|ws://host:port> [--model lockstep|rollback|state_sync] [--delay N] [--headless] [--bot [--seed N]] [--seconds N]", .text = "Join a match hosted at host:port over UDP (4242 is the port unless the host chose another; an address without one is refused), or at a ws://host:port URL over WebSocket (a host started with --ws-port), with the same project, with a window or --headless; it plays the host's model, which the host names as it lets it in (--model names one, and a host playing another refuses the join). --bot presses a seeded random walk over the input map instead of the keys (the one net simulate presses; --seed picks it, 1 by default): one machine can fill a server with players. A state-sync client prints its corrections and any desync when it ends. Sends datagrams to that host and to nobody else." },
    .{ .syntax = "zigame serve <dir> [--port N] [--ws-port N] [--bind ADDR] [--max-players N] [--seconds N]", .text = "Run a dedicated server for this project (docs/NETWORKING.md -> \"A dedicated server\"): state sync with no player of its own, no window, no GPU and no sound. Players join at any time, up to --max-players (16; 1 to 16), and leave; a leaver's slot goes to the next, and it runs on with nobody there. It listens on UDP --port (4242; 0 for any free one) on --bind (every interface, 0.0.0.0, unless told; 127.0.0.1 for this machine only), and with --ws-port N on that TCP port of the same interface too, for browser pages (?join=ws://<server>:N) and ws:// bots (0 for any free one); it prints the addresses to join, a status line every 10 s (players, bytes a second each way, tick p50/p99) and one at the end. --seconds N stops it after N seconds. Sends datagrams only to the players who joined (docs/PRIVACY.md)." },
    .{ .syntax = "zigame rumble <dir> [pattern] [--strength S] [--low L] [--high H] [--left L] [--right R] [--seconds N] [--pad N] [--player N] [--json]", .tool = "rumble" },
    .{ .syntax = "zigame fighter <dir> frames <moveset> [--move NAME] [--json]", .tool = "fighter_frames" },
    .{ .syntax = "zigame vat <dir> <model> [--clips A,B] [--fps N] [--json]", .tool = "bake_vat" },
    .{ .syntax = "zigame sfx <dir> [preset] [--seed N] [--params <json-object>] [--out assets/sounds/x.wav] [--from assets/sounds/x.wav] [--json]", .tool = "make_sound" },
    .{ .syntax = "zigame texture <dir> <dot|star|ring|gradient|puff> [size] [--params <json-object>] [--seed N] [--out assets/x.png] [--json]", .tool = "make_texture" },
    .{ .syntax = "zigame effect <dir> ls | show <name> [--json]", .tool = "effects" },
    .{ .syntax = "zigame effect <dir> make \"<one sentence>\" [--name N] [--like fire] [--set \"size=2 color=#3388ff\"] [--file whole.json] [--replace] [--no-strip] [--json]", .tool = "make_effect" },
    .{ .syntax = "zigame effect <dir> strip <name> [--set \"size=2\"] [--frames N] [--seconds S] [--size WxH] [--light auto|day|dusk|night] [--motion still|swing|fly] [--lift M] [--seed N] [--simple] [--out .zigame/x.png] [--json]", .tool = "effect_strip" },
    .{ .syntax = "zigame effect <dir> bake <name> [--fluid F] [--sheet 8x8] [--side 128] [--start S] [--seconds S] [--out assets/effects/x.six.jpg] [--json]", .tool = "bake_effect" },
    .{ .syntax = "zigame effect <dir> check [name] [--json]", .text = "Read every effect file and open every picture it names, and say what is wrong, as `zigame check` does. Exit 1 when one cannot be played as it is written." },
    .{ .syntax = "zigame effect <dir> sprites [--json]", .text = "List the pictures an effect can use without a file: dots, sparks, rings, runes, smoke, fire." },
    .{ .syntax = "zigame music <dir> [mood] [--key K] [--tempo N] [--bars N] [--intro N] [--instruments melody,bass,pads,drums,arpeggio] [--lead W] [--seed N] [--volume V] [--params <json-object>] [--out assets/music/x.wav] [--from assets/music/x.wav] [--json]", .tool = "make_music" },
    .{ .syntax = "zigame scene <dir> ls", .tool = "list_entities" },
    .{ .syntax = "zigame scene <dir> get <id>", .tool = "get_entity" },
    .{ .syntax = "zigame scene <dir> spawn <name> [json]", .tool = "spawn" },
    .{ .syntax = "zigame scene <dir> set <id> <component> <json>", .tool = "set_component" },
    .{ .syntax = "zigame scene <dir> rename <id> <name>", .tool = "rename" },
    .{ .syntax = "zigame scene <dir> rm <id>", .tool = "destroy" },
    .{ .syntax = "zigame scene <dir> save [path]", .tool = "save_scene" },
    .{ .syntax = "zigame mcp <dir> [--port N]", .text = "Serve the project over MCP (HTTP on 127.0.0.1) for a terminal agent; writes .mcp.json." },
    .{ .syntax = "zigame how-to <dir> \"<question>\" [--detail]", .tool = "how_to" },
    .{ .syntax = "zigame schema <dir> [component]", .tool = "get_schema" },
    .{ .syntax = "zigame eval <dir> <expression>", .tool = "eval" },
    .{ .syntax = "zigame lua <dir> <chunk> [--json]", .tool = "run_lua" },
    .{ .syntax = "zigame checkpoint <dir> \"<summary>\" [--picture <png>|game|editor|<bookmark>] [--json]", .tool = "checkpoint" },
    .{ .syntax = "zigame undo <dir>", .text = "Undo one checkpoint: revert the newest agent turn or direct edit that is not already undone (a `git revert`, so history stays linear and nothing is rewritten) and reload the scene. Repeatable down to the project's first checkpoint; a rollback ends the run." },
    .{ .syntax = "zigame redo <dir>", .text = "Put back what `zigame undo` took away, one checkpoint at a time: reverts the newest undo that has not been reapplied and reloads the scene. Refuses once the redo run has ended (nothing was undone, or a new checkpoint after the undos ended it), or when the working tree has uncommitted changes." },
    .{ .syntax = "zigame test <dir> [tests-dir | tests/file.lua] [--filter X] [--scene S] [--json] [--junit <path>] [--update-golden] [--no-new-golden] [--no-pictures] [--no-native]", .tool = "run_tests" },
    .{ .syntax = "zigame events <dir> [--since N] [--kind K] [--entity N] [--max N] [--json]", .tool = "events" },
    .{ .syntax = "zigame bench <dir> [--scene S] [--frames N] [--render WxH] [--runs N] [--compare] [--write-baseline] [--baseline file.json] [--reason TEXT] [--chrome-trace out.json] [--json]", .tool = "bench" },
    .{ .syntax = "zigame snapshot <dir> <name>", .tool = "snapshot" },
    .{ .syntax = "zigame snapshot <dir> ls", .tool = "list_snapshots" },
    .{ .syntax = "zigame replay <dir> ls", .tool = "list_replays" },
    .{ .syntax = "zigame crowd <dir> stats [--json]", .tool = "crowd_stats" },
    .{ .syntax = "zigame cloth <dir> stats [--json]", .tool = "cloth_stats" },
    .{ .syntax = "zigame animation <dir> states <entity> [--frames N] [--json]", .tool = "animation_states" },
    .{ .syntax = "zigame animation <dir> graph <entity|file> [--out g.png] [--frames N] [--scale S] [--json]", .tool = "animation_graph" },
    .{ .syntax = "zigame limbs <dir> [--seconds N] [--json]", .tool = "limb_stats" },
    .{ .syntax = "zigame check-creature <dir> (<model> | --entity <id>) [--out .zigame/<folder>] [--questions] [--json]", .tool = "check_creature" },
    .{ .syntax = "zigame nav <dir> report [--entity <id>] [--at x,y,z] [--radius M] [--frames N] [--out map.png] [--floor Y] [--json]", .tool = "nav_report" },
    .{ .syntax = "zigame nav <dir> route <id|x,y,z> <id|x,y,z> [--entity <id>] [--radius M] [--height M] [--jump-far M] [--jump-up M] [--drop M] [--out map.png] [--floor Y] [--json]", .tool = "nav_route" },
    .{ .syntax = "zigame ragdolls <dir> [--seconds N] [--json]", .tool = "ragdoll_stats" },
    .{ .syntax = "zigame body <dir> make assets/x.glb [--mass KG] [--force] [--json]", .tool = "make_body" },
    .{ .syntax = "zigame body <dir> show assets/x.glb [--json]", .tool = "get_body" },
    .{ .syntax = "zigame progress <dir> ls [--json]", .tool = "get_progress" },
    .{ .syntax = "zigame progress <dir> reset", .tool = "reset_progress" },
    .{ .syntax = "zigame player <dir> ls [player=N] [--json]", .tool = "player_settings" },
    .{ .syntax = "zigame player <dir> set <option> <value> [player=N]", .text = "One of a player's own options: text.size 1.5, shake 0, look.invert_y on (`ls` lists them all)" },
    .{ .syntax = "zigame player <dir> bind <control> <input> [swap|take|both] [slot=2] [player=N]", .text = "Give a control another key or button (J, Mouse2, west, righttrigger). An input another control has is refused until you say what becomes of that one: swap, take or both" },
    .{ .syntax = "zigame player <dir> clear <control> keyboard|pad [slot=2] [player=N]", .text = "Take an input away from a control" },
    .{ .syntax = "zigame player <dir> once <control> on|off [player=N]", .text = "Press a control once instead of holding it" },
    .{ .syntax = "zigame player <dir> reset [controls|options|<control>] [player=N]", .text = "Back to how the game is: everything, or only the part you name" },
    .{ .syntax = "zigame scene <dir> reparent <id> <parent|none> [--index N] [--local]", .tool = "reparent" },
    .{ .syntax = "zigame scene <dir> duplicate <id> [id ...]", .tool = "duplicate" },
    .{ .syntax = "zigame scene <dir> ragdoll [--at x,y,z] [--parent <id>] [--name N]", .tool = "make_ragdoll" },
    .{ .syntax = "zigame scene <dir> break <id>", .tool = "break_now" },
    .{ .syntax = "zigame scene <dir> pose <id> [pose-json] [--strength S] [--balance B] [--limp|--recover]", .tool = "ragdoll_pose" },
    .{ .syntax = "zigame scene <dir> bones <id> [bones-json] [--release] [--limb NAME --to fk|ik] [--save-as NAME] [--detail] [--json]", .tool = "pose_bones" },
    .{ .syntax = "zigame scene <dir> shapes <id> [shapes-json] [--only] [--instead on|off] [--filter TEXT] [--detail] [--json]", .tool = "blend_shapes" },
    .{ .syntax = "zigame scene <dir> move|rotate|scale <id[,id...]> <x> <y> <z> [--absolute] [--space world|local]", .tool = "transform" },
    .{ .syntax = "zigame scene <dir> aim <id> <x> <y> <z> | <id> <target-id> [--flat]", .tool = "aim" },
    .{ .syntax = "zigame scene <dir> place <rows-json> [--scene scenes/x.json|ui/x.json] [--group G] [--clear]", .tool = "place" },
    .{ .syntax = "zigame scene <dir> edit <rows-json | rows.json | ->", .tool = "edit_entities" },
    .{ .syntax = "zigame scene <dir> read [<id[,id...]>] [--filter F] [--component C] [--components A,B]", .tool = "get_entities" },
    .{ .syntax = "zigame scene <dir> unpack <id>", .tool = "unpack_spawner" },
    .{ .syntax = "zigame asset <dir> add <file> [--kind texture|model|sound|font|hdri] [--at x,y,z] [--onto <id>] [--fit-height M] [--license L] [--author A] [--source S] [--json]", .tool = "import_asset" },
    .{ .syntax = "zigame asset <dir> add <file|folder|kit.zip>... [--into F] [--kinds model,texture] [--within F] [--fit-height M] [--license L] [--author A] [--source S] [--json]", .tool = "import_assets" },
    .{ .syntax = "zigame asset <dir> fetch <https-url> [--into F] [--kinds K] [--within F] [--fit-height M] [--license L] [--author A] [--source S] [--json]", .tool = "fetch_asset" },
    .{ .syntax = "zigame asset <dir> credit <path> [--license L] [--author A] [--source S] [--title T] [--attribution TEXT] | --remove | --refresh", .tool = "credit_asset" },
    .{ .syntax = "zigame asset <dir> ls [--json]", .tool = "list_assets" },
    .{ .syntax = "zigame asset <dir> render assets/x.glb[#Node] [--views front,back,left,right,top,three_quarter,turntable|none] [--clip NAME] [--frames N] [--size WxH] [--body] [--out .zigame/<folder>] [--json]", .tool = "render_asset" },
    .{ .syntax = "zigame remove-file <dir> <path> [--json]", .tool = "remove_file" },
    .{ .syntax = "zigame asset <dir> borrow assets/x.glb [assets/y.glb] [--clips '{\"Walk\":\"walk_forward\"}'] [--bones JSON] [--turns JSON] [--stride N] [--feet on|off] [--hands on|off] [--remove] [--detail] [--json]", .tool = "borrow_clips" },
    .{ .syntax = "zigame asset <dir> rm <path> [--force]", .text = "Delete a file from assets/ (and what is beside it for it: its .import.json, a skinned model's .body.json, .poses.json and .clips.json). Refuses while any scene, screen, time line, conversation, material file or script names it — --force deletes it anyway. That is the person's alone: the agent's `remove_file` takes only what nothing uses, and Undo brings it back." },
    .{ .syntax = "zigame prefab <dir> ls [--json]", .tool = "list_prefabs" },
    .{ .syntax = "zigame prefab <dir> make <id> [--out prefabs/<name>.json]", .tool = "make_prefab" },
    .{ .syntax = "zigame prefab <dir> instantiate <prefabs/x.json> [--at x,y,z] [--standing] [--parent <id>] [--name N]", .tool = "instantiate" },
    .{ .syntax = "zigame prefab <dir> apply <id>", .tool = "apply_prefab" },
    .{ .syntax = "zigame prefab <dir> revert <id> [--component C [--field F]]", .tool = "revert_overrides" },
    .{ .syntax = "zigame scenes <dir> ls [--json]", .tool = "list_scenes" },
    .{ .syntax = "zigame scenes <dir> new <path>", .tool = "create_scene" },
    .{ .syntax = "zigame scenes <dir> duplicate <from> <to>", .tool = "duplicate_scene" },
    .{ .syntax = "zigame scenes <dir> rename <from> <to> [--json]", .tool = "rename_scene" },
    .{ .syntax = "zigame scenes <dir> start <path>", .tool = "set_start_scene" },
    .{ .syntax = "zigame scenes <dir> rm <path> [--force]", .text = "Delete a scene file. Refuses while it is the start scene, and while another scene, a screen or project.json names it — --force deletes it anyway. There is no MCP tool for this: a scene is a person's work to throw away (D19)." },
    .{ .syntax = "zigame add [dir] <git-url|/path/to/repo|zigame:<name>>[#rev] [--rev R] [--json]", .tool = "add_package" },
    .{ .syntax = "zigame packages [dir] ls [--json]", .tool = "list_packages" },
    .{ .syntax = "zigame packages [dir] add <url> [--rev R] [--json]", .tool = "add_package" },
    .{ .syntax = "zigame packages [dir] update <name> [--rev R] [--json]", .tool = "update_package" },
    .{ .syntax = "zigame packages [dir] rm <name> [--force] [--json]", .tool = "remove_package" },
    .{ .syntax = "zigame tool <dir> ls [--json]", .tool = "list_project_tools" },
    .{ .syntax = "zigame tool <dir> <name> [json] [--json]", .tool = "call_project_tool" },
    .{ .syntax = "zigame history [dir] [--limit N] [--json]", .tool = "history" },
    .{ .syntax = "zigame start-history [dir] [--json]", .tool = "start_history" },
    .{ .syntax = "zigame trail <dir> [--since N] [--json]", .tool = "edit_trail" },
    .{ .syntax = "zigame rollback <dir> <id> (--delete|--keep-aside) (--save-first|--discard) [--json]", .text = "Restore an older checkpoint's tree as a NEW commit (nothing is rewritten, and the later checkpoints stay). It prints the plan and REFUSES unless you say what happens to the files it would delete (--delete or --keep-aside, which moves them to .zigame/aside/) and to any uncommitted work (--save-first, which commits it as its own checkpoint, or --discard). Each is only needed when the plan says so." },
    .{ .syntax = "zigame rollback <dir> --latest (--delete|--keep-aside) (--save-first|--discard) [--json]", .text = "Return to latest: roll forward to the checkpoint the line was at before the rollbacks. Same required flags, same plan." },
    .{ .syntax = "zigame version [dir] save <name> [--at <id>] | list | delete <name> [--json]", .text = "Name a checkpoint so it can be found again (an annotated git tag v/<slug>), list the names, or remove one. Deleting a version never touches the checkpoint. Bare `zigame version` prints the engine version instead." },
    .{ .syntax = "zigame fork [dir] new <name> [--from <id>] | list | switch <name> (--delete|--keep-aside) (--save-first|--discard) | main <name> | compare <a> <b> [--json]", .text = "Try something on a branch. `new` creates fork/<slug> without switching to it; `list` shows every fork with how far ahead of and behind the main line it is; `switch` checks one out (same required flags as rollback, same plan); `main` promotes the fork you are on to the main line and keeps the old one as a fork; `compare` diffs two revisions by file and, for scenes, by entity and component field." },
    .{ .syntax = "zigame aside [dir] list [--json] | restore <id> [--json] | delete <id> [--json]", .text = "The sets of files kept aside under .zigame/aside/: what a rollback or a switch would have deleted, what --discard threw away, and what was in no checkpoint where the history wrote a file (that comes back by itself once the project is where it was). `list` says how much room each takes. `restore` commits what it puts back, but for what was in no checkpoint, and removes the set. `delete` deletes one set for good; none goes by itself." },
    .{ .syntax = "zigame ui dump <dir> [--pane shell|chat|preview|drawer|welcome|tour|views|graph] [--scale 1|1.75|2] [--ui-scale 0.8-2] [--theme standard|high-contrast] [--state rest|hover] [--live] [--format tree|json]", .text = "Draw one frame of the editor headless over <dir> and print every widget: its source file and line, its border and content rects in logical pixels (and physical ones at scale > 1), what it asked for, its gravity, expand and flags. The layout tool: cheaper than a screenshot and it carries the line to fix (docs/TESTING.md). --state hover parks the pointer over the preview first, which is the only way its overlay toolbar is drawn at all. --ui-scale is the person's interface size on top of the display (the same physical window, so a smaller logical one) and --theme the editor's palette (docs/EDITOR.md -> Accessibility)." },
    .{ .syntax = "zigame ui lint <dir> [--pane …] [--scale …] [--ui-scale …] [--theme …] [--live] [--baseline <file>] [--json]", .text = "The same frame, run through the layout rules: a lone child off the centre of its button, text that does not fit, a value column that does not line up, a label off its row's centre line, a hit target under 24 px, a sibling gap off the 4 px grid, a child outside its parent, siblings overlapping, and edges off the physical pixel at fractional scales. One line per finding, then a count per rule; exit 1 when anything is found. --baseline names a lint-baseline.json whose findings are somebody else's to fix: they are listed apart and do not fail the run, and with no --pane or --scale every pane is measured at every scale, and at the interface sizes the ratchet measures (1.0 x 1.5, 1.75 x 1.25)." },
    .{ .syntax = "zigame ui shots <dir> [--pane …] [--scale …] [--ui-scale …] [--theme …] [--live] [--out <dir>]", .text = "Render each pane headless to .zigame/ui/<pane>@<scale>.png (or into --out), to look at. --live draws the game's picture in the preview, as the running editor does, instead of \"preparing preview…\": for a screenshot of anything over it. zigame's own recorded pictures are written by its tests (ZIGAME_UI_FIXTURES=write)." },
    .{ .syntax = "zigame vars <dir> ls [--json]", .tool = "get_variables" },
    .{ .syntax = "zigame vars <dir> set <name> <value> | add <name> <number>", .tool = "set_variable" },
    .{ .syntax = "zigame input <dir> ls [--json]", .tool = "get_input_map" },
    .{ .syntax = "zigame input <dir> set <action> [--keys A,B] [--negative-keys A,B] [--mouse left] [--buttons south,dpright] [--negative-buttons dpleft] [--axes leftx,-lefty] [--kind digital|axis] [--dead-zone F] [--invert] [--scale F] ['{\"trigger\":\"hold\",\"seconds\":0.4}'] | rm <action>", .tool = "set_input_map" },
    .{ .syntax = "zigame input <dir> context <name> [priority=N] [on] [alone] [menus] | <name> rm", .text = "A context of the input map (project.json input.contexts): the actions that name it (set jump '{\"contexts\":[\"on_foot\"]}') answer only while it is on. on: from the start; else an InputContext component, an enter_context row or zigame.input.enter_context turns it on. A key two contexts bind goes to the higher priority; alone turns every lower one off; menus is on by itself while a screen has the input. on=off undoes a word." },
    .{ .syntax = "zigame input <dir> players <1-8>", .text = "How many people play at this machine (project.json input.local_players). With more than one, each controller drives its own player." },
    .{ .syntax = "zigame input <dir> controllers [--json]", .tool = "controllers" },
    .{ .syntax = "zigame input <dir> join on|off|<1-8>", .text = "The join screen (project.json input.join_screen, D50): with two or more local players each person presses a button on their own controller, or a key, to take a seat before play. off deals the controllers instead; a number is how many seats it waits for before Start plays (input.join_minimum) and turns it on." },
    .{ .syntax = "zigame input <dir> hands off|<prefix>[=<label>]...", .text = "One keyboard for two people (project.json input.keyboard_hands): each hand is named by its actions' prefix (hands p1_ p2_), owns the keys those actions bind, and takes its own seat on the join screen, labelled Left hand and Right hand unless given one (p2_=Arrows). off keeps the keyboard whole." },
    .{ .syntax = "zigame input <dir> join_actions default|<action>...", .text = "What takes a seat on the join screen (project.json input.join_actions): by default ui_accept and ui_join_start (A, Start, Enter, Space, a click), never B or Esc. A hand presses one with its own key (join_actions ui_accept ui_join_start light: F for p1_light, J for p2_light)." },
    .{ .syntax = "zigame input <dir> controls all|<action>...", .text = "Which actions a player of this game has (project.json input.controls): the controls page lists these alone, a touch screen has a button for these alone, and options that only the others hear of are left out. The others still work. A game that plays with the engine's own actions names the ones it reads (controls Horizontal jump), or its page offers Fire and Interact that do nothing. all is every action again." },
    .{ .syntax = "zigame input <dir> rumble <name> <low,high,seconds[,left,right]>... | <name> rm", .text = "A rumble pattern of the project's own (project.json input.rumbles): up to 12 beats one after the other, each two motor strengths from 0 to 1, its seconds, and the triggers' motors where they are to shake (rumble cannon 1,0.6,0.15 0,0,0.05 0.4,0.1,0.3). A rumble row, zigame.input.rumble and `zigame rumble` then take its name, as they take the engine's (hit, explosion, ...); one of the same name takes the engine's place." },
    .{ .syntax = "zigame input <dir> lights off|<rrggbb>...", .text = "The colour of each player's controller, in their order (project.json input.lights): lights 2b7bff ff4030, with a # before each or without. off leaves the controllers the light they came with. A pad_light row and zigame.input.light change one for a moment or for good." },
    .{ .syntax = "zigame input <dir> lost_controller pause|go_on", .text = "What happens when the controller of somebody who plays is gone (project.json input.lost_controller): pause holds the game and says whose is missing until it is back; go_on, the default, plays on." },
    .{ .syntax = "zigame input <dir> drop_in on|off", .text = "Whether a controller nobody holds takes a free seat while the game plays, by the press that takes one on the join screen (project.json input.drop_in; off by default)." },
    .{ .syntax = "zigame input <dir> haptics on|off", .text = "The project's rumble switch (project.json input.haptics). Off turns every rumble into a recorded no-op: reaction rows, zigame.input.rumble and the rumble tool still write their trace rows, and no controller moves." },
    .{ .syntax = "zigame timeline <dir> ls | show <name> [second|list] [--from N] [--detail] | fields [list] [--json]", .tool = "get_timeline" },
    .{ .syntax = "zigame timeline <dir> shots <name> <words>... | set <name> <path> <value>... | add <name> <list> <row>... | rm <name> <path>... [--json]", .tool = "set_timeline" },
    .{ .syntax = "zigame timeline <dir> strip <name> [second]... [--frames N] [--size WxH] [--out p.png] | play <name> [--json]", .tool = "timeline_strip" },
    .{ .syntax = "zigame screen <dir> ls [--json]", .text = "Every screen this game has: its name, its file, whether it comes up when the game starts, and whether it pauses the world and captures input while it is up (docs/UI.md)." },
    .{ .syntax = "zigame screen <dir> layout [name] [--size WxH] [--language <tag>|long] [--detail] [--json]", .text = "Measure a screen for a window: every widget with the rectangle it lands on and the text it shows (of a list, its first row in sight; --detail for them all), a line for each list (its rows, how many are in sight, what it is sorted by), then the layout findings over it (a widget outside its panel, two overlapping, a line that does not fit, a button under the hit target). This is how a screen is checked at 800x600 without looking at a picture. --language says it in one of the game's languages; long is its own lines, longer, for before there is a translation." },
    .{ .syntax = "zigame screen <dir> check [name] [--size WxH]... [--language <tag>|long] [--json]", .text = "Look at every screen (or one) as a player meets it, at 800x600, 1920x1080, 3440x1440 and 3840x2160 and in every language of the game, and name what is wrong with what to write instead: words cut off or on top of each other, a widget outside its panel, words that do not stand out, a target too small for a finger, letters the font lacks, a widget a pad never comes to, a screen with no way out. The game runs in a copy of its own from its start: nothing is saved. --size, as often as you like, looks at those windows instead. Exit 1 when there is an error." },
    .{ .syntax = "zigame window <dir> ls | set <json-object>", .text = "Read or save game window title, width, height, fullscreen and vsync. Set overlays only the named fields; null resets a field. Changes apply on the next run and in packaged games." },
    .{ .syntax = "zigame audio <dir> ls | set <json-object>", .text = "Read or save bus names and starting gains. Partial buses maps preserve other values; null resets a built-in or removes a custom bus. Apply requires stopped play. Runtime set_bus_volume remains temporary." },
    .{ .syntax = "zigame rendering <dir> ls | set <json-object>", .text = "Read or save rendering defaults. Partial post_process fields preserve other values; null resets a field or removes the global fallback. Camera PostProcess components keep priority, including explicit disable. {\"resolution\":{\"scale\":0.67}} draws the scene smaller than the screen (0.33 to 2), with the HUD at full size, and rebuilds the picture from the frames before it; \"upscaler\":\"spatial\" uses one frame alone. \"frame_rate\":60 has the game's window choose the scale that holds it. {\"textures\":{\"budget_mb\":1536}} is the graphics memory textures may take, {\"textures\":{\"streaming\":false}} holds each one whole. Applies during play and pause too." },
    .{ .syntax = "zigame trust ls | add <dir> | rm <dir>", .text = "The folders you trust to run their own code on this computer (your own trusted.json, never a project's; the editor's trust card and Settings > Privacy keep the same list). A command that opens a folder you have not trusted and that could run something of its own (.claude/ hooks, extra .mcp.json servers, native code in src/ or .native/, tools/*.lua, packages) lists it and asks at the terminal; nobody at a terminal (a script, CI) is never asked and the folder stays untrusted: no native code built or loaded, no project tools. `add` trusts a folder as it is now (a change to what it could run asks again), `rm` forgets it, `ls` lists them. --trust on any command, or ZIGAME_TRUST=1, answers yes ahead (docs/PRIVACY.md -> \"Trusting a project\")." },
    .{ .syntax = "zigame turbo ls | check <policy> | log [run-id] | new <policy>", .text = "Turbo mode's own files: `ls` lists the policies (safe is built in; yours are turbo/<policy>.json in your own config folder, %APPDATA%\\zigame\\turbo, ~/.config/zigame/turbo) and why one does not load; `check` prints what a run under a policy may do, its limits and the never-list, exit 1 when it does not load; `log` lists the runs in your state folder (%LOCALAPPDATA%\\zigame\\turbo, ~/.local/state/zigame/turbo) with how each ended, and `log <run-id>` prints one run's log, one JSON line per answer; `new` writes turbo/<policy>.json as a copy of safe for you to edit, never over a file that is there. Turbo mode itself is turned on in the editor (Settings > Permissions, --turbo, /turbo); no agent tool reads or changes any of it." },
    .{ .syntax = "zigame lanes <dir> [ls] [--json]", .tool = "lane_ls" },
    .{ .syntax = "zigame lanes <dir> new [name] [--agent-id ID] [--label TEXT] [--json]", .tool = "lane_new" },
    .{ .syntax = "zigame lanes <dir> stop <name> [--json]", .tool = "lane_stop" },
    .{ .syntax = "zigame lanes <dir> merge <name> [--plan] [--take lane|main|<item>=lane|main,...] [--files a,b] [--entities scenes/main.json#4,...] [--json]", .tool = "merge_lane" },
    .{ .syntax = "zigame lanes <dir> rm <name> [--force] [--discard] [--json]", .text = "Take a lane away: its worker stopped, its folder .claude/worktrees/<name> removed, its branch kept as fork/<name> (--discard deletes it), uploaded with your Upload setting; past your limit of kept lane copies the oldest are deleted and named, never your own forks. A lane with files not in a checkpoint is refused unless --force. Yours alone: no agent tool does it." },
    .{ .syntax = "zigame lanes <dir> keep [--max-kept N] [--upload | --no-upload] [--json]", .text = "Your kept lane copies: how many lanes' forks are kept after rm (20 unless you change it, 0 to 1000; past it the oldest are deleted when the next is kept, never your own forks) and whether each is pushed to the project's git remote (off unless you turn it on). Yours, for every project, beside signing.json; with no option it says what they are, the remote and the copies kept now. Yours alone: no agent tool does it." },
    .{ .syntax = "zigame worker <lane dir>", .text = "A lane's headless worker: the editor and `zigame mcp` start one per lane, and you never need to. It holds the lane's own session and renderer, serves MCP on 127.0.0.1 behind a token it reads from standard input (never the command line), writes {\"port\":P,\"pid\":N} on standard output once it serves, and exits on a stop line or when standard input closes (its editor is gone)." },
    .{ .syntax = "zigame signing ls [--json] | set <json-object> | test [--json]", .text = "Code signing on THIS machine, never in a project: the setup lives in your own config directory (%APPDATA%\\zigame\\signing.json, ~/.config/zigame/signing.json). `set` merges {\"windows\":{\"thumbprint\":\"<40 hex>\"}} (a certificate in your store), or {\"windows\":{\"pfx\":\"C:\\\\certs\\\\studio.pfx\",\"pfx_password_env\":\"STUDIO_PFX_PASSWORD\"}} (the password stays in that variable), and/or {\"macos\":{\"identity\":\"Developer ID Application: ...\",\"notary_profile\":\"<xcrun notarytool store-credentials profile>\"}}; null resets a field or removes a platform. `zigame build` then signs what it makes, after the single file's payload is appended; unset, the build says what players will see instead. `ls` shows what is set up, whether a build would sign now, and what SmartScreen and Gatekeeper do to unsigned games; `test` signs a scratch program with the setup and verifies it (signtool verify /pa, codesign --verify): passed, untrusted (a certificate this computer does not trust), failed with the tool's words, not_set_up or not_here; exit 1 unless it passed (docs/PACKAGING.md -> \"Signing and what players see\"). The Settings sheet's Code signing page is the same setup and Test." },
    .{ .syntax = "zigame perf <dir> [--frames N] [--replay in.replay] [--frame N] [--scene s] [--render WxH] [--json]", .text = "Why is it slow? The answer comes first: whether a frame fits the budget, what costs the most (the script with its entity and line, the light, the model, its texture or material, the effect) and what to change; then what is next, and every system and GPU pass with what is under it. Plays the game headless for N frames (300 when unset: five seconds) or a recording, goes back to its slowest second, and draws that moment with and without each suspect. A game that is fast and still stutters is told so, with what happened in the frames it stopped at (a level loaded, a shader made, a garbage collection); --frame N opens one of them. The picture is 1920x1080, or the recording's. Changes nothing in the project." },
    .{ .syntax = "zigame perf <dir> --memory [--frames N | --replay in.replay] [--scene s] [--render WxH] [--json]", .text = "What holds the memory? Plays the saved scene in a session nobody sees (600 frames unless you say; --replay plays a recording) and looks at what is kept near the start, half way and at the end: every texture, model, sound, script and collision shape by its file, on the graphics card and in RAM, the entities by their name, and what the renderer keeps for itself. The answer comes first: whether it grew at every look or passes perf.memory_budget_mb, the file or the script's own table that is behind it, and what to change if it should have stopped by then." },
    .{ .syntax = "zigame perf <dir> ls | set <json-object>", .text = "Read or save the budgets (project.json perf): budget_ms, the milliseconds one frame (tick plus render) may take before the editor's perf overlay draws its budget line red and a sustained breach (45 of the last 60 frames) becomes a warning in the chat (16.6, 60 Hz, when unset; null resets), memory_budget_mb, the megabytes GPU textures, meshes, the ECS, the Lua heap and decoded audio may hold together, warned about the same way (none when unset; null removes it), effects_ms, the milliseconds of the graphics card's time all effects in a picture may take, kept by drawing them with fewer particles (a quarter of budget_ms when unset; 0 is no limit), and download_budget_mb, the megabytes the game's own files may take in a build, which check and a build warn past (none when unset; null removes it). A bench holds a run to the frame, the memory and the download. The overlay's warnings have no command: a CLI process has no live session, so they are the editor's overlay and the get_perf tool." },
    .{ .syntax = "zigame network <dir> ls | set <json-object>", .text = "Read or save how the game plays over the network (project.json net; null resets one). Lockstep's tick_rate: how many times a second it exchanges input frames and steps the match (60, every fixed step, when unset; 30, 20 or 15 send fewer frames and digests while the game still steps at 60 Hz). State sync's relevance (how many metres from a client's player a Replicated thing is told at all; 0, everywhere, when unset), sight (true: only what that player could see is told) and bytes_per_second (the most one client is sent; 30000 when unset, 3000 to 35000). Every peer must agree, and the game identity covers project.json, so peers on different settings never meet; refused while a match is live." },
    .{ .syntax = "zigame metadata <dir> ls | set <json-object>", .text = "Read or save game version, author and icon. Partial patches preserve unrelated fields; null resets. Icons are square PNG files under assets/, 16 to 4096 pixels, validated before saving. Saved metadata applies to the next game launch and package." },
    .{ .syntax = "zigame camera <dir> ls [--json]", .tool = "list_camera_bookmarks" },
    .{ .syntax = "zigame camera <dir> set <json-object>", .tool = "set_camera_bookmark" },
    .{ .syntax = "zigame camera <dir> rm <slot|name>", .tool = "delete_camera_bookmark" },
    .{ .syntax = "zigame permissions <dir> ls [--json] | add <tool> | deny <tool> | rm <tool> [--all-projects] | reset | bypass on|off", .text = "What decides whether the agent asks you, in this project (D33, D49), kept for you on this computer (%APPDATA%\\zigame\\permissions.json, ~/.config/zigame/permissions.json), never in the project, for every agent CLI alike. `ls` lists what you always allow (Always allow on the chat's approval card, or `add`) and always deny (`deny`: refused without a card, and the agent is told why; a deny wins over an allow), each with when, and whether every prompt is skipped. `add`, `deny` and `rm` take --all-projects for the list every project shares (never a project tool's allow: it is for its tools file as it was). `rm` takes a tool off both lists, `reset` forgets everything this project always allows. `bypass on` skips every permission prompt in this project (dangerous: shell commands, file edits, downloads, the network, spending credits and publishing run without asking; Codex runs without its sandbox), only in a project you trust, until `bypass off`. The same lists are Settings > Permissions and /permissions in the chat; no agent tool can read or change any of it." },
    .{ .syntax = "zigame tags <dir> ls [--json]", .tool = "list_tag_colors" },
    .{ .syntax = "zigame tags <dir> set <tag> <color|auto>", .tool = "set_tag_color" },
    .{ .syntax = "zigame snap <dir> ls | set <json-object>", .text = "Read or save the editor gizmo's snapping steps (project.json editor.snap): grid in metres, angle_degrees, scale_step. Set overlays only the named fields; null resets a field to its default (0.5, 15, 0.1). A running editor's gizmo uses a step saved through its own session at once." },
    .{ .syntax = "zigame environment <dir> ls", .tool = "get_environment" },
    .{ .syntax = "zigame environment <dir> set <json-object> | preset <noon|sunset|night>", .tool = "set_environment" },
    .{ .syntax = "zigame weather <dir> ls", .text = "The scene's Weather component as JSON, or null when it has none." },
    .{ .syntax = "zigame weather <dir> set <kind|json-object> [--in <seconds>]", .text = "Give the scene a weather and save it: clear, cloudy, overcast, rain, storm, snow, fog or sandstorm, or an object of Weather fields. --in is how long its changes take from now on, 0 to 3600 seconds. The scene's Weather is made when it has none." },
    .{ .syntax = "zigame style <dir> ls [--json]", .tool = "get_art_style" },
    .{ .syntax = "zigame style <dir> set <realistic|low_poly|toon|anime|comic|pixel|painterly|retro|none> [--json]", .tool = "set_art_style" },
    .{ .syntax = "zigame physics <dir> ls | set <json-object>", .text = "Read or save physics mode, gravity and collision layers/ignored pairs. Partial object patches preserve other fields; null resets a field. The stopped preview applies the new simulation; active or paused play refuses changes." },
    .{ .syntax = "zigame theme <dir> ls [--json]", .text = "The project's UI theme: the colour roles every widget names, the corner radius, the text sizes and the safe area." },
    .{ .syntax = "zigame theme <dir> set <clean|pixel|rounded>", .text = "Restyle the whole UI from one preset, written into project.json's theme. Widgets that left a colour empty or a radius at -1 follow it at once." },
    .{ .syntax = "zigame theme <dir> fonts [--json]", .tool = "list_fonts" },
    .{ .syntax = "zigame theme <dir> fonts add <name>...", .text = "Copy fonts zigame bundles into the project (assets/fonts/<folder>/ with its OFL.txt, a fonts entry and a credit) for a Text or Label that names one itself; a theme or style naming one brings it in on its own." },
    .{ .syntax = "zigame strings <dir> ls [--language <tag>] [--json]", .text = "Every line of strings.json: the keys a Text, a Label or a Button names with @key. The table is optional; an empty list means the project has none. --language reads the table of another language (strings.de.json)." },
    .{ .syntax = "zigame strings <dir> set <key> <value> | rm <key> [--language <tag>]", .text = "Write or delete one line. The file is written back sorted, so two edits of the same table are the same bytes. --language writes it in another language's table, which begins with its first line." },
    .{ .syntax = "zigame subtitles <dir> ls [--json]", .tool = "subtitles" },
    .{ .syntax = "zigame subtitles <dir> set <sound> <words> [speaker=<who>] [at=<seconds>] [seconds=<seconds>] | rm <sound> [at=<seconds>]", .text = "What a sound says, or that it says nothing. at= is one line of a longer recording, that many seconds after it starts; seconds= how long the words stay (0: as long as they take to read)" },
    .{ .syntax = "zigame subtitles <dir> speaker <who> [#rrggbb] [name=<what the player reads>] | rm speaker=<who>", .text = "Somebody who speaks: the colour of their name, and the name as it is read (@key looks it up in strings.json)" },
    .{ .syntax = "zigame subtitles <dir> place bottom|top", .text = "Where on the window the words are" },
    .{ .syntax = "zigame colorblind <dir> <picture.png> [see=protan|deutan|tritan] [helped] [out=<seen.png>] [--json]", .tool = "check_colorblind" },
    .{ .syntax = "zigame docs components [--out <file>]", .text = "Print the built-in component table: every component with its description and every field with its type, default and range, generated from the component metadata itself. --out <file> writes it back into that file between the generated markers (docs/PROJECT_FORMAT.md carries one, and a test fails when it has drifted)." },
    .{ .syntax = "zigame docs effects [--out <file>]", .text = "Print every block and field of an effect file with its type, default and range, the built-in pictures and sounds and the ready effects, generated from what the parser reads. --out docs/EFFECTS.md writes it back between the generated markers." },
    .{ .syntax = "zigame docs features [--out <file>]", .text = "Print what zigame can do as one page, docs/FEATURES.md: every feature with where to click and what it needs, and what people ask first. --out <file> writes the whole file. From the same list the agent answers from (src/project/features.zig)." },
    .{ .syntax = "zigame features [words]", .text = "What zigame can do. With words (`zigame features trailer`, quoted or not): where that is, what it needs and whether this computer has it, the same answer as /help in the chat. No project, no agent." },
    .{ .syntax = "zigame agent-setup [claude|codex|antigravity|gemini] [--json]", .text = "Which coding agents are on this computer, and what comes next: the setup card in the chat, in a terminal. With an agent's name: whose it is, what it costs (with the day that was looked up), and what installing it would run. It only looks. No project." },
    .{ .syntax = "zigame agent-setup <agent> install | sign-in", .text = "install runs the maker's own installer (claude.ai, chatgpt.com, antigravity.google), says how far it is, and finds the program without a new terminal; sign-in runs the agent's own sign-in, which opens the browser. Yours to run: no agent tool does either." },
    .{ .syntax = "zigame agent-setup accounts [--json]", .text = "Every account of every agent that zigame knows on this computer, and how it stands: ready, not signed in, not installed, too old. A variable is named, never shown." },
    .{ .syntax = "zigame agent-setup <agent> sign-in [--account <name>] [--way <way>] | sign-out [--account <name>]", .text = "Sign in to one of your accounts, or out of it, with the agent's own program. --way takes another way in than the usual one: a code on another device, an API key (asked for, never on the command line), a gateway. A wrong --way lists them." },
    .{ .syntax = "zigame agent-setup <agent> add --name <name> | change --account <name> [--program <path>] [--folder <path>] [--arguments <line>] [--variable NAME=value] [--secret NAME] [--model <name>] [--without NAME]", .text = "Another account of an agent, or changes to one: your own program, its config folder (~ is your home), what it is started with, its variables and more models for the picker. --secret asks for the value, which nobody can read back. Several --variable, --secret, --model and --without may stand in one line. Yours alone, at a terminal." },
    .{ .syntax = "zigame agent-setup <agent> remove --account <name> | use --account <name> [--project <dir>]", .text = "remove forgets the account and its secrets, never its folder. use picks the account a project works with; each keeps its own conversation." },
    .{ .syntax = "zigame agent-setup git [install]", .text = "Whether Git is here, which undo and the history need, and how it comes to this system. install brings it: on Windows Git for Windows' own small build, checked, into zigame's folder; on a Mac Apple's window for its developer tools; on Linux the command is yours to type, for it asks for your password." },
    .{ .syntax = "zigame doctor [--json]", .text = "What this computer has of what zigame needs: a coding agent, Git, and what some features can use (Blender, ffmpeg), with what comes next. It changes nothing." },
    .{ .syntax = "zigame runtimes pin <tag|runtimes.json-url> [--out <file>]", .text = "Maintainers: read a release's runtimes.json (the release workflow attaches it; a tag means the engine's own GitHub release), download every runtime it names, check each one's size, sha256 and executable format, and print the pin -- or write it to --out, which is src/package/runtimes/<engine version>.json in the engine's tree (docs/PACKAGING.md)." },
    .{ .syntax = "zigame runtimes bundle [--out <dir>] [--signed <folder>]", .text = "Maintainers: wrap this zigame in the download a person installs on this platform, into --out (default downloads): zigame.app on macOS (tools/mac/make_dmg.sh puts it in the .dmg), zigame-windows-x86_64.zip on Windows, zigame-linux-x86_64.tar.gz and zigame.AppDir (appimagetool makes the AppImage) on Linux -- each with LICENSE and THIRD_PARTY_NOTICES.md, each opening the editor. --signed zips the zigame/ folder an earlier bundle left on Windows again, whose zigame.exe was signed since (docs/PACKAGING.md -> \"What signs a release\")." },
    .{ .syntax = "zigame runtimes [ls [--json] | fetch <windows-x86_64|linux-x86_64|macos-aarch64|all>]", .text = "The zigame runtimes this engine pins for packaging to another platform (docs/PACKAGING.md -> \"Cross-packaging\"): each target's size, whether it is this machine, cached or not downloaded, and the release it comes from. fetch downloads one (or all) into the per-user cache and verifies its size and sha256; a build does the same on demand." },
    .{ .syntax = "zigame engine [ls [dir]] [--refresh] [--json]", .tool = "list_engines", .text = "The zigame versions kept side by side, so a project runs on the one its project.json names (docs/PACKAGING.md -> \"Engines kept side by side\"): the ones released, which are on this machine and what the others weigh; with a project, the version it runs on and a newer fix for it when one is known (offered, never taken by itself). Asks nobody; --refresh first reads the list of releases signed by zigame's release key, which is how a fix made after this zigame is learned of." },
    .{ .syntax = "zigame engine fetch <version>", .tool = "fetch_engine", .text = "Download that zigame version from its release and keep it beside the others (about 50 MB on macOS and Windows, 220 MB on Linux). Its size and SHA-256 must be what this zigame, or the signed list of releases, says; it is checked again before every start. A damaged one is replaced; nothing else is ever deleted. Exit 1 when nothing was kept." },
    .{ .syntax = "zigame engine keep <dir>", .tool = "keep_engine", .text = "Copy the version a project runs on into the project, in .zigame/engine/, so it opens with no cache and no network. Says the bytes it takes: the engine's whole size. It is in no checkpoint and no packaged game, and it is checked before every start like any other. Downloads nothing: exit 1 when the version is not on this computer (zigame engine fetch first)." },
    .{ .syntax = "zigame upgrade <dir> [--to <version>] [--try] [--json]", .tool = "upgrade_project", .text = "Try an upgrade before it is taken (docs/PACKAGING.md -> \"Upgrading a project\"): copy the project outside it, play the copy on the project's own engine (pictures of each scene, each screen's layout, the play tests, the replays, a short bench), bring its files forward one version at a time, play it on this zigame (or --to <version>), and print every difference, the worst first. Then take it: the copy's changes become one checkpoint, `upgrade: <old> -> <new>`, and `zigame undo` brings back the files and the old engine. --try stops before taking it. A project's engine that is not on this computer is not fetched: the report is one-sided and says how to get it." },
    .{ .syntax = "zigame upgrade <dir> again|report|take|leave [--json]", .tool = "upgrade_project", .text = "The try's next step: again plays the copy once more after a fix made in it (the report names the copy's folder), report prints what it found, take writes it into the project as one checkpoint (refused when a file it changes was changed in the project since), leave deletes the copy." },
    .{ .syntax = "zigame behaviour <dir> [ls] [--json]", .tool = "get_behaviour" },
    .{ .syntax = "zigame behaviour <dir> on|off <name|all> [--json]", .tool = "set_behaviour" },
    .{ .syntax = "zigame saves <dir> [ls] [--json]", .tool = "list_saves" },
    .{ .syntax = "zigame saves <dir> keep <slot|progress> [--name <name>]", .tool = "keep_save" },
    .{ .syntax = "zigame saves <dir> check [<name>] [--json]", .tool = "check_saves", .text = "Whether players' old saves still work: starts the game, loads each sample of tests/saves/ as a player's game does, lets the scripts bring it forward (zigame.save.on_load), and says what each one lost and why. Exits 1 when one does not load whole. `zigame upgrade` does it by itself." },
    .{ .syntax = "zigame publish-workflow <dir> [--targets windows-x86_64,linux-x86_64,macos-aarch64] [--sign] [--force] [--json]", .text = "\"Publish from GitHub\": write .github/workflows/zigame-publish.yml into the project and make it one edit: checkpoint. On every v* tag pushed to GitHub it builds the game on each platform's own runner with that platform's tools (Windows: single-file exe + Inno Setup installer; Linux: tarball + AppImage; macOS: .app + .dmg) from the zigame runtime this engine pins, checked by sha256, and attaches them to the tag's release. Only pinned platforms get a job; --targets picks some. A workflow zigame did not write is kept unless --force. --sign signs the Windows builds with signtool and a .pfx from the repository secrets ZIGAME_SIGN_PFX (base64) and ZIGAME_SIGN_PASSWORD, and the macOS .app with codesign + notarytool from ZIGAME_MAC_P12, ZIGAME_MAC_P12_PASSWORD, ZIGAME_NOTARY_APPLE_ID, ZIGAME_NOTARY_TEAM_ID and ZIGAME_NOTARY_PASSWORD, which you set with `gh secret set <NAME>` (docs/PACKAGING.md -> \"Signing on GitHub\"). The MCP tool is write_publish_workflow (it never forces)." },
    .{ .syntax = "zigame update-check <dir>", .text = "Dev: run one update check against the zigame-launch.json in <dir> (a `zigame build` bundle) and print what it decided, staging a newer verified build under .update/ but never swapping it in — that only happens on the game's own next start." },
    .{ .syntax = "zigame update check [--json]", .text = "Is a newer zigame out? Asks GitHub once, now, for the latest release's runtimes.json (on the pre-release channel, the newest release's, betas and release candidates included: zigame update channel; nothing else is sent; nothing installs) and prints this version, the newest and its release page; --json prints the check_engine_update answer. What it read is kept in the editor's own editor.json, so the editor's line shows a newer one when its daily check is on (docs/EDITOR.md -> \"A newer zigame\"). Exit 1 when GitHub could not be reached or its answer could not be read." },
    .{ .syntax = "zigame update apply", .text = "Update this copy of zigame: download the newest release for this kind of install from GitHub (the person typing it is the consent), check it against zigame-update.json, signed with zigame's release key built into this program (size, SHA-256, the program inside; on macOS the app's signature and Gatekeeper), and put it in place when no zigame editor of this install is open, keeping the old version for rollback; with one open it goes in at the editor's next start. An MSI install is upgraded by Windows Installer once the command exits. A copy that is not a zigame download (a package manager's, a build from source) or a folder you cannot write says so and changes nothing. Projects keep their engine version. Exit 1 when nothing was updated (docs/PACKAGING.md -> \"zigame updates itself\")." },
    .{ .syntax = "zigame update rollback", .text = "Go back to the zigame version the last update replaced (kept on disk; nothing downloads), now when no editor of this install is open, else at its next start. Exit 1 when no earlier version is kept." },
    .{ .syntax = "zigame update channel [stable|pre-release]", .text = "Which zigame releases are offered, kept in the editor's own editor.json: stable (full releases only, the default) or pre-release (betas and release candidates too). With no word it prints the channel. The version check, Update and restart, Install updates automatically and zigame update apply all follow it, and only a version newer than the one running is ever offered: back on stable, a release candidate stays until a newer full release, and one downloaded for the next start is dropped. Nothing is fetched. Exit 1 for a word that names no channel (docs/PACKAGING.md -> \"zigame updates itself\")." },
    .{ .syntax = "zigame update new-key <secret-key-file>", .text = "Maintainers: make zigame's release key. Writes the secret half to <secret-key-file> (never over an existing file; readable by you alone; keep it out of every repository) and prints the public half, which goes into src/package/update_release_key.zig." },
    .{ .syntax = "zigame update sign <downloads-dir> <version> <secret-key-file>", .text = "Maintainers: write <downloads-dir>/zigame-update.json, the release's signed list: the size, SHA-256 and release URL of each zigame download in the folder (zigame-windows-x86_64.zip and .msi, zigame-macos-aarch64.app.tar.gz, zigame-linux-x86_64.AppImage and .tar.gz), signed with the secret key; it expires 180 days after signing. A key whose public half is not the one built into this zigame signs nothing. Attach it to the release with the downloads." },
    .{ .syntax = "zigame update sign-engines <pins-dir> <out-dir> <secret-key-file> [--replaced <version>/<platform>,...]", .text = "Maintainers: write <out-dir>/zigame-engines.json, the signed list of every release: each version's program for each platform, with its release URL, size and SHA-256, from a folder of pins (a release's runtimes.json, named <version>.json). A zigame made before a release learns from it which engine to fetch for a project. Nothing is signed when a pin is not a release's, when a release named by the list already published (that zigame-engines.json, put in <pins-dir>) is missing or changed, or when the key is not the one built into zigame. --replaced 1.0.1/macos-aarch64 takes that one program although it is not the one the published list names, because its file was replaced on purpose since, and prints the size and digest it had and has. It expires 180 days after signing; tools/release/engine_list.sh gathers the pins and runs this." },
    .{ .syntax = "zigame update finish-msi <install-dir> [start [<project-dir>]]", .text = "Started by zigame itself, from a copy outside the install: waits for every editor of an MSI install to close, checks the downloaded .msi against its signed list again, runs it with msiexec /qn (a per-user upgrade), keeps it for rollback, and with start opens zigame again (on the project that was open). The updater window shows its steps, when there is a display." },
    .{ .syntax = "zigame planet <dir> stats [--json]", .tool = "planet_stats" },
    .{ .syntax = "zigame planet <dir> regenerate <id> [--at x,y,z] [--radius R] [--json]", .tool = "regenerate_region" },
    .{ .syntax = "zigame planet <dir> dig|fill|smooth <id> --at x,y,z [--radius R] [--json]", .tool = "edit_planet" },
    .{ .syntax = "zigame copies <dir> ls <id> [--at x,y,z] [--radius R] [--limit N] [--json]", .tool = "list_copies" },
    .{ .syntax = "zigame copies <dir> place <id> --at x,y,z [--standing] [--turn D] [--scale S] [--json]", .tool = "edit_copies" },
    .{ .syntax = "zigame copies <dir> remove <id> --at x,y,z [--radius R] [--json]", .tool = "edit_copies" },
};

/// The description of an MCP tool by name (comptime; unknown names fail to compile).
pub fn toolDescription(comptime name: []const u8) []const u8 {
    // One `inline for` over every tool, per usage line: the quota is a function
    // of `api.tools.len` x `usage_lines.len` and has to grow with them.
    @setEvalBranchQuota(40_000);
    inline for (api.tools) |tool| {
        if (comptime std.mem.eql(u8, tool.name, name)) return tool.description;
    }
    @compileError("no MCP tool named " ++ name);
}

/// Write the usage text.
pub fn usage(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("zigame — AI-first game engine\n\nUsage:\n");
    inline for (usage_lines) |line| {
        try writer.print("  {s}\n      {s}\n", .{ line.syntax, comptime line.description() });
    }
    try writer.writeAll(
        \\
        \\Scene edits (`scene spawn|set|rename|rm`) load the project's default scene, apply the
        \\change and save it back. Component JSON follows `zigame schema <dir> <Component>`.
        \\
        \\Sound: `run` in a window, a packaged game, the editor and `sound` play on this
        \\machine's sound device; `run --headless`, `run --replay` and every other
        \\command stay silent, and tests never make noise. ZIGAME_AUDIO=none mutes a
        \\run (device and null force the other two modes). `sound` waits --seconds N
        \\(default 2) so the clip can finish.
        \\
        \\`rumble` opens this machine's controllers itself, sends one rumble through the
        \\op (the project's input.haptics switch applies) and waits it out; it exits 1
        \\when no controller took it. It answers "does this pad rumble at all": a
        \\one-shot process has no game running, so it cannot answer "does the GAME
        \\rumble" -- that is a reaction row or a script in a running editor or `zigame
        \\run`, the agent's `rumble` tool on that live host, and `events --kind rumble`.
        \\
        \\`snapshot <dir> ls` and `replay <dir> ls` list what is on disk; `ls` is a
        \\reserved word there, so a snapshot cannot be called "ls". A recording is RUN
        \\with `zigame run <dir> --replay <file>`: the `replay` op, which re-runs it in a
        \\SECOND session, so the world you have open is never touched. `get_timings` has
        \\no command of its own — a CLI process has no live session whose frames could be
        \\measured, so `zigame bench <dir>` is the terminal's door and the tool is the
        \\editor's.
        \\
        \\`rollback` and `fork switch` never guess: run one without the flags to see the
        \\plan, then again with the flags it asked for. `rollback`, `fork switch`,
        \\`fork main`, `version delete` and `aside restore` are yours, not the agent's —
        \\they have no MCP tool (docs/HISTORY.md).
        \\
    );
}

/// **What a command line nobody can read is answered with**: what is wrong, how
/// its command is written, and where all commands are. Not the whole help: its
/// hundreds of lines would push what is wrong out of sight.
pub fn writeMistake(writer: *std.Io.Writer, typed: []const []const u8, err: ParseError) std.Io.Writer.Error!void {
    try writer.print("zigame: {s}\n\n", .{describeError(err)});
    for ([_]bool{ true, false }) |whole| {
        var written = false;
        for (usage_lines) |line| {
            if (!isUsageOf(line.syntax, typed, whole)) continue;
            try writer.print("  {s}\n", .{line.syntax});
            written = true;
        }
        if (written) break;
    }
    try writer.writeAll("`zigame --help` lists every command.\n");
}

/// Whether `syntax` is how the command that `typed` begins with is written; with
/// `whole`, only when the word after it is there too: `net join`, `scene <dir> spawn`.
fn isUsageOf(syntax: []const u8, typed: []const []const u8, whole: bool) bool {
    var tokens = std.mem.tokenizeScalar(u8, syntax, ' ');
    _ = tokens.next();
    // A bare `zigame --port 0` is the editor.
    const command = if (typed.len == 0 or std.mem.startsWith(u8, typed[0], "-")) "editor" else typed[0];
    if (!std.mem.eql(u8, std.mem.trim(u8, tokens.next() orelse return false, "[]"), command)) return false;
    if (!whole) return true;
    var action = tokens.next() orelse return false;
    if (action[0] == '<') action = tokens.next() orelse return false;
    var words = std.mem.tokenizeScalar(u8, action, '|');
    while (words.next()) |word| {
        for (typed[@min(typed.len, 1)..@min(typed.len, 3)]) |said| if (std.mem.eql(u8, word, said)) return true;
    }
    return false;
}

/// Describe a parse error for the user.
pub fn describeError(err: ParseError) []const u8 {
    return switch (err) {
        error.UnknownCommand => "unknown command",
        error.UnknownOption => "unknown option",
        error.MissingOptionValue => "option needs a value",
        error.InvalidOptionValue => "invalid option value (--agent " ++ agent_names ++ ", --size WxH, --render WxH, --camera game|editor|<bookmark>, --template empty|sandbox3d|platformer|top_down_2d|platformer_game, --example mushroom_forest|sky_climb|afterimage|seedworld|swarmfall|knockabout, --space world|local, --port N, --ws-port N, --seconds N, --volume V, --pitch P, --low/--high 0..1, --pad 1..8, --path-traced=1..16384)",
        error.MissingArgument => "missing argument",
        error.TooManyArguments => "too many arguments",
        error.UnknownSceneAction => "scene action must be ls, get, spawn, set, rename, rm, save, reparent, duplicate, move, rotate, scale, ragdoll, break, pose, bones, shapes, aim, place, edit, read or unpack",
        error.UnknownVersionAction => "version action must be save, list or delete (`zigame version [dir] list`)",
        error.UnknownForkAction => "fork action must be new, list, switch, main or compare (`zigame fork [dir] list`)",
        error.UnknownAsideAction => "aside action must be list, restore or delete (`zigame aside [dir] list`)",
        error.UnknownAssetAction => "asset action must be add, ls, rm, fetch, credit, render or borrow (`zigame asset <dir> ls`)",
        error.UnknownPrefabAction => "prefab action must be ls, make, instantiate, apply or revert (`zigame prefab <dir> ls`)",
        error.UnknownScenesAction => "scenes action must be ls, new, duplicate, rename, start or rm (`zigame scenes . ls`)",
        error.UnknownUiAction => "ui action must be dump, lint or shots (`zigame ui dump .`)",
        error.UnknownRuntimesAction => "runtimes action must be ls, fetch, pin or bundle (`zigame runtimes fetch linux-x86_64`)",
        error.UnknownScreenAction => "screen action must be ls, layout or check (`zigame screen . check`)",
        error.UnknownThemeAction => "theme action must be ls, set or fonts (`zigame theme . set pixel`, `zigame theme . fonts`)",
        error.UnknownCopiesAction => "copies action must be ls, place or remove (`zigame copies . ls 3`)",
        error.UnknownPlanetAction => "planet action must be stats, regenerate, dig, fill or smooth (`zigame planet . stats`)",
        error.UnknownWindowAction => "window action must be ls or set (`zigame window . ls`)",
        error.UnknownPhysicsAction => "physics action must be ls or set (`zigame physics . ls`)",
        error.UnknownAudioAction => "audio action must be ls or set (`zigame audio . ls`)",
        error.UnknownMetadataAction => "metadata action must be ls or set (`zigame metadata . ls`)",
        error.UnknownCameraAction => "camera action must be ls, set or rm (`zigame camera . ls`)",
        error.UnknownTagsAction => "tags action must be ls or set (`zigame tags . set enemy red`)",
        error.UnknownPermissionsAction => "permissions action must be ls, add, deny, rm, reset or bypass (`zigame permissions . rm run_lua`)",
        error.UnknownSnapAction => "snap action must be ls or set (`zigame snap . set '{\"grid\":0.25}'`)",
        error.UnknownEnvironmentAction => "environment action must be ls, set or preset (`zigame environment . preset sunset`)",
        error.SecondsWithoutWeather => "--in wants a weather to change to (`zigame weather . set rain --in 10`)",
        error.UnknownWeatherAction => "weather action must be ls or set (`zigame weather . set rain --in 10`)",
        error.UnknownStyleAction => "style action must be ls or set (`zigame style . set toon`)",
        error.UnknownRenderingAction => "rendering action must be ls or set (`zigame rendering . ls`)",
        error.UnknownPerfAction => "perf takes a project alone (why is it slow?), or ls or set for its budgets (`zigame perf . set '{\"budget_ms\":33.3}'`)",
        error.UnknownNetworkAction => "network action must be ls or set (`zigame network . set '{\"tick_rate\":30}'`)",
        error.UnknownNetAction => "net action must be simulate, host, join, serve or told (`zigame net simulate . --peers 2 --model rollback --latency 150`)",
        error.MissingPort => "net join needs the host's port after its address (`zigame net join . 192.168.0.20:4242`): it is 4242 unless the host chose another, and `zigame net host` prints it",
        error.UnknownCrowdAction => "crowd action must be stats (`zigame crowd . stats`)",
        error.UnknownClothAction => "cloth action must be stats (`zigame cloth . stats`)",
        error.UnknownEffectAction => "effect action must be ls, show, make, strip, check, bake or sprites (`zigame effect . ls`)",
        error.UnknownAnimationAction => "animation action must be states or graph (`zigame animation . states 3`, `zigame animation . graph 3`)",
        error.UnknownNavAction => "nav action must be report or route (`zigame nav . report`, `zigame nav . route 3 10,0,4`)",
        error.UnknownBodyAction => "body action must be make or show (`zigame body . make assets/hero.glb`)",
        error.UnknownProgressAction => "progress action must be ls or reset (`zigame progress . ls`)",
        error.UnknownPlayerAction => "player action must be ls, set, bind, clear, once or reset (`zigame player . ls`)",
        error.UnknownStringsAction => "strings action must be ls, set or rm (`zigame strings . set play Play`)",
        error.UnknownSubtitlesAction => "subtitles action must be ls, set, rm, speaker or place (`zigame subtitles . set assets/voice/gate.wav \"The gate is open.\" speaker=Mira`)",
        error.UnknownFighterAction => "fighter action must be frames (`zigame fighter . frames assets/fighters/rei.moves.json`)",
        error.UnknownTimelineAction => "timeline action must be ls, show, fields, shots, set, add, rm, strip or play (`zigame timeline . strip intro`)",
        error.UnknownTripoAction => "tripo takes key set|clear|status, or a project and check, generate, poll, download, clean, import, jobs or budget (`zigame tripo . check prop art/refs/crate.png`)",
        error.UnknownDocsWhat => "docs takes one subject: components, features or effects (`zigame docs components`)",
        error.UnknownTrustAction => "trust action must be ls, add <dir> or rm <dir> (`zigame trust add ./cloned-game`)",
        error.UnknownUpdateAction => "update takes check, apply, rollback, channel, new-key, sign or sign-engines (`zigame update check`: is a newer zigame out?)",
        error.UnknownUpgradeAction => "upgrade takes again, report, take or leave after the folder (`zigame upgrade . --try`, then `zigame upgrade . take`)",
        error.UnknownBehaviourAction => "behaviour takes ls, on or off after the folder (`zigame behaviour .`, then `zigame behaviour . on <name>`)",
        error.UnknownSavesAction => "saves takes ls, keep <slot> or check after the folder (`zigame saves .`, then `zigame saves . keep slot1 --name v1`)",
        error.UnknownEngineAction => "engine takes ls [dir], fetch <version> or keep <dir> (`zigame engine fetch 1.0.0`)",
        error.UnknownSetupAgent => "agent-setup knows claude, codex, antigravity, gemini and git (`zigame agent-setup codex`)",
        error.UnknownSetupAction => "agent-setup does install, sign-in, sign-out, add, change, remove or use with an agent (`zigame agent-setup codex install`), and install with git",
        error.UnknownTurboAction => "turbo action must be ls, check <policy>, log [run-id] or new <policy> (`zigame turbo check night`)",
        error.UnknownLanesAction => "lanes action must be ls, new [name], stop <name>, rm <name>, merge <name> or keep (`zigame lanes . new sky --label \"a red sky\"`)",
        error.UnknownSigningAction => "signing action must be ls, set or test (`zigame signing set '{\"windows\":{\"thumbprint\":\"<40 hex digits>\"}}'`)",
        error.UnknownVarsAction => "vars action must be ls, set or add (`zigame vars . ls`)",
        error.UnknownInputAction => "input action must be ls, set, rm, context, controls, haptics, players, controllers or join (`zigame input . ls`)",
        error.UnknownInputKind => "--kind must be digital or axis",
        error.UnknownPublishAction => "publish action must be ls, set, plan, upload or connect (`zigame publish . plan`); with none it builds a release",
        error.UnknownBlenderAction => "blender action must be status, setup, run, render, export or check mesh|rig|animation (`zigame blender . status`)",
        error.UnknownPackagesAction => "packages action must be ls, add, update or rm (`zigame packages . ls`)",
        error.UnknownDriveAction => "drive takes the driver file, then status, transcript, send, answer, decide, stop or capture (`zigame drive /tmp/zd.json status`)",
    };
}

test {
    _ = @import("args_tests.zig");
    _ = @import("old_commands.zig");
    _ = @import("new_commands.zig");
    _ = @import("net_address.zig");
    // `zigame add`, `packages` and `tool`: core tier, like the parser.
    _ = @import("package_commands.zig");
    _ = @import("engine_commands.zig");
    _ = @import("engine_handover.zig");
    // The console a double-clicked zigame lets go of: decided from the parse.
    _ = @import("console_release.zig");
    // `zigame build` lives in `src/package/`, which has no C dependencies and
    // is reached from `core.zig` through this file — so its tests run in the
    // fast `zig build test` rather than only in `test:all`.
    _ = @import("../package/package.zig");
    // `zigame drive` and the driver's tools: core tier, so the fast
    // target catches the agent's server listing a driver tool.
    _ = @import("drive_command.zig");
}
