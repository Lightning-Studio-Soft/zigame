//! **What zigame can do**, one row per feature as a person thinks of it ("Models
//! from your pictures", "Several agents at once"), never one per tool. What
//! the agent answers (`how_to`), `/help <words>`, `zigame features`,
//! `docs/FEATURES.md` and what the editor shows of itself all read this list, so
//! a feature is described once and in the same words everywhere.
//!
//! **Every sentence here is a promise.** Try the thing or read its code before
//! you write one, and change the row in the commit that changes the feature.
//! What a test can hold, it holds: every door, `/` command, settings page, key
//! and doc section a row names is there, and everything of those kinds belongs to
//! a row (`features_tests.zig`, `editor/feature_doors_tests.zig`).
//!
//! ## A new row, in a minute
//!
//! 1. Copy the row nearest to it, in the area it belongs to. The first three of
//!    an area are the examples "what can it do" answers with.
//! 2. Write two or three questions a person would ask in `knowhow/asked.zig`,
//!    then the row's `also`: the words of theirs that its sentences lack.
//! 3. Give it what it brings: `commands`, `sheets`, `settings`, `recipes`, … A
//!    name may end in `*` (`tripo_*`). A new `/` command of an old feature is one
//!    word in that feature's row.
//! 4. `zig-out/bin/zigame docs features --out docs/FEATURES.md` writes the page again.
//! 5. `tools/zig build test -Dtest-filter=features -Dtest-filter=asked`, then
//!    `test:engine -Dtest-filter=feature_doors`: each says what is missing, by name.
const std = @import("std");
const builtin = @import("builtin");

/// The parts of the list, in the order a person meets them.
pub const Area = enum {
    make,
    look,
    play,
    players,
    agent,
    back,
    share,
    zigame,

    /// Its heading.
    pub fn title(self: Area) []const u8 {
        return switch (self) {
            .make => "Make a game",
            .look => "Look and sound",
            .play => "Play and test",
            .players => "Players and network",
            .agent => "Working with the agent",
            .back => "Going back",
            .share => "Sharing the game",
            .zigame => "zigame itself",
        };
    }

    /// One line under the heading.
    pub fn about(self: Area) []const u8 {
        return switch (self) {
            .make => "From the first idea to levels, rules and worlds.",
            .look => "Models, materials, light, animation, sound and music.",
            .play => "Play it as it grows, record it, find what is wrong with it.",
            .players => "Controls, several players on one screen, and online.",
            .agent => "Your own coding agent, and how much you let it do.",
            .back => "Nothing you or the agent do is final, once git (free) is on the computer.",
            .share => "A program people can download, or a page they open.",
            .zigame => "The editor: its look, its settings, its updates.",
        };
    }
};

/// Something a feature needs besides zigame.
pub const Need = enum {
    agent,
    claude_code,
    git,
    blender,
    tripo,
    certificate,
    itch,
    ffmpeg,
    web_space,

    /// Its name, for a short label ("Needs Blender").
    pub fn title(self: Need) []const u8 {
        return switch (self) {
            .agent => "A coding agent",
            .claude_code => "Claude Code",
            .git => "Git",
            .blender => "Blender",
            .tripo => "A Tripo account",
            .certificate => "A certificate",
            .itch => "An itch.io account",
            .ffmpeg => "ffmpeg, for an MP4",
            .web_space => "A place on the web",
        };
    }

    /// What a project calls it where it keeps what the person said to an offer
    /// of it (`offers.zig`). Empty for what is never offered.
    pub fn name(self: Need) []const u8 {
        return switch (self) {
            .agent, .claude_code, .git, .web_space => "",
            .blender => "Blender",
            .tripo => "Tripo",
            .certificate => "Certificate",
            .itch => "itch.io",
            .ffmpeg => "ffmpeg",
        };
    }

    /// What it is, whose it is and who sets its price, to follow "Needs: ".
    pub fn says(self: Need) []const u8 {
        return switch (self) {
            // Outside: https://help.openai.com/en/articles/11369540, checked 2026-12-22
            // Outside: https://antigravity.google/docs/plans.md, checked 2026-12-23
            .agent => "an agent of your own: Claude Code, Codex (a free ChatGPT account will do) or Antigravity CLI (a free Google account will do), or Gemini CLI with a paid API key; its maker sets the price",
            .claude_code => "Claude Code as the agent",
            .git => "Git, a free program (git-scm.com)",
            .blender => "Blender, a free program",
            // Outside: https://www.tripo3d.ai/help/credit/how-do-credits-work, checked 2026-12-22
            .tripo => "a Tripo account of your own: every model costs credits of its developer platform (a plan on Tripo's website has others), and Tripo sets the price",
            .certificate => "a certificate of your own, paid by the year: for Windows from a certificate authority, for a Mac from Apple, who set the price",
            .itch => "an itch.io account (free)",
            .ffmpeg => "nothing; with ffmpeg installed (free) the video is an MP4, without it an AVI",
            .web_space => "a place on the web that can hold two files",
        };
    }

    /// What this computer has of it, to follow "On this computer: ". Empty for
    /// what a computer cannot tell, and for a git that is there: nearly everybody
    /// who needs one has it. Says that a key is set, never the key.
    pub fn saysHere(self: Need, arena: std.mem.Allocator, look: Look) error{OutOfMemory}![]const u8 {
        const which = look.which;
        return switch (self) {
            .agent, .claude_code, .web_space => "",
            .git => if (look.is_here) "" else "no git, so no Undo and no history yet",
            .blender => if (!look.is_here) "no Blender yet (/blender)" else if (which.len == 0) "Blender is here" else try std.fmt.allocPrint(arena, "Blender {s} is here", .{which}),
            .tripo => if (look.is_here) "a Tripo key is set" else "no Tripo key yet (Settings → Art tools)",
            .certificate => if (!look.is_here) "no certificate chosen (Settings → Code signing)" else if (which.len == 0) "a certificate is chosen" else try std.fmt.allocPrint(arena, "a certificate is chosen {s}", .{which}),
            .itch => if (look.is_here) "itch.io is connected" else "itch.io is not connected yet (/publish)",
            .ffmpeg => if (look.is_here) "ffmpeg is here" else "no ffmpeg, so an AVI",
        };
    }

    /// What a look for it on this computer found.
    pub const Look = struct {
        is_here: bool,
        /// Which one, where the words name it: Blender's version ("4.5"), the
        /// systems a certificate is for ("for a Mac").
        which: []const u8 = "",
    };

    /// Whether the person pays somebody for it (never zigame, which is free).
    pub fn isPaid(self: Need) bool {
        return switch (self) {
            .agent, .claude_code, .tripo, .certificate => true,
            .git, .blender, .itch, .ffmpeg, .web_space => false,
        };
    }

    /// Whether the feature works without it.
    pub fn isOptional(self: Need) bool {
        return self == .ffmpeg;
    }
};

/// Where a feature opens in the editor, by the names the editor gives its own
/// doors: this file knows no editor code, and `feature_doors_tests` holds every
/// name to a real one.
pub const Door = union(enum) {
    /// Nowhere to click: it is asked for in the chat, or done in the picture.
    none,
    /// A sheet over the picture (`preview_sheets.Sheet`).
    sheet: []const u8,
    /// A page of Settings (`settings_catalog.Page`), and the row to show on it
    /// (`settings_catalog.Setting`; empty for the page's top).
    settings: struct { page: []const u8, row: []const u8 = "" },
    /// A `/` command, without the `/`.
    command: []const u8,
};

/// **A link to a feature**, as an answer in the editor's chat writes it:
/// `[Connect Tripo](zigame:show/tripo)`. A click shows it where it is.
pub const link_scheme = "zigame:";
pub const show_link = link_scheme ++ "show/";
/// And one to the sheet that lists them all.
pub const list_link = show_link ++ "features";

/// **The features `answer` has a row for**, in its order, as many as `buffer`
/// holds: a line that begins with a feature's name (`1. Name: …`, `### Name`). A
/// name in the middle of a sentence is not one.
pub fn rowsIn(answer: []const u8, buffer: []*const Feature) []*const Feature {
    var count: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, answer, '\n');
    while (lines.next()) |line| {
        if (count == buffer.len) break;
        const row = rowText(line);
        for (all) |*feature| {
            if (!std.mem.startsWith(u8, row, feature.name)) continue;
            const rest = row[feature.name.len..];
            if (rest.len > 0 and rest[0] != ':' and rest[0] != '*' and !std.mem.startsWith(u8, rest, " (new in ")) continue;
            buffer[count] = feature;
            count += 1;
            break;
        }
    }
    return buffer[0..count];
}

/// A line without its number and its Markdown.
fn rowText(line: []const u8) []const u8 {
    var digits: usize = 0;
    while (digits < line.len and std.ascii.isDigit(line[digits])) digits += 1;
    const numbered = digits > 0 and std.mem.startsWith(u8, line[digits..], ". ");
    return std.mem.trimStart(u8, if (numbered) line[digits + 2 ..] else line, "#*- ");
}

/// A section of one of the engine's docs: `EDITOR.md`, "The chat".
pub const Section = struct {
    file: []const u8,
    heading: []const u8,
};

/// One feature.
pub const Feature = struct {
    /// Its name in code: stable, never shown.
    key: []const u8,
    /// Its name, as a person would say it.
    name: []const u8,
    area: Area,
    /// What it gives you, in a plain sentence or two.
    what: []const u8,
    /// Where to click, what to press or what to say. True today.
    how: []const u8,
    needs: []const Need = &.{},
    opens: Door = .none,
    /// Something to say to the agent that shows it at work.
    ask: []const u8,
    /// Where its document is, and where more of it is.
    doc: Section,
    more_docs: []const Section = &.{},
    /// The words people use for it that the sentences above lack. Never shown.
    also: []const u8 = "",
    /// The first version that has it.
    since: []const u8 = "1.0",

    // What it is made of. Everything of these kinds that zigame has belongs to a
    // row, or to `no_feature` with a reason; a name may end in `*`.

    /// `/` commands, without the `/`.
    commands: []const []const u8 = &.{},
    /// Sheets over the picture.
    sheets: []const []const u8 = &.{},
    /// Pages of Settings.
    settings: []const []const u8 = &.{},
    /// Recipes of the agent's guide (`agent_recipes`).
    recipes: []const []const u8 = &.{},
    /// Templates and example games.
    templates: []const []const u8 = &.{},
    /// Categories of the "Add component" menu.
    components: []const []const u8 = &.{},
};

/// The names a keyboard has for the keys a row mentions: `Ctrl` is `Cmd` on a
/// Mac, but for the few keys macOS keeps for itself, which are written out.
pub const Keys = struct {
    mod: []const u8,
    photo: []const u8,
    photo_save: []const u8,

    pub const mac: Keys = .{ .mod = "Cmd", .photo = "Cmd+F11", .photo_save = "Cmd+Shift+F11" };
    pub const others: Keys = .{ .mod = "Ctrl", .photo = "F11", .photo_save = "Shift+F11" };
    pub const here: Keys = if (builtin.os.tag == .macos) mac else others;
};

/// A browser game answers no questions about zigame, so its download has none of
/// this text.
const web = builtin.cpu.arch.isWasm();

/// Every feature, area by area, the ones to show first at the head of each, with
/// this computer's key names.
pub const all: []const Feature = if (web) &.{} else rows(.here);

/// The same with the key names of Windows and Linux: what a document says, the
/// same on every computer that writes it.
pub const documented: []const Feature = if (web) &.{} else rows(.others);

/// The feature called `key`, or null.
pub fn find(key: []const u8) ?*const Feature {
    for (all) |*feature| {
        if (std.mem.eql(u8, feature.key, key)) return feature;
    }
    return null;
}

/// What a name in a row stands for: itself, or with a `*` at its end everything
/// that starts like it.
pub fn covers(pattern: []const u8, name: []const u8) bool {
    if (std.mem.endsWith(u8, pattern, "*")) return std.mem.startsWith(u8, name, pattern[0 .. pattern.len - 1]);
    return std.mem.eql(u8, pattern, name);
}

/// A kind of thing that belongs to a row.
pub const Kind = enum {
    command,
    sheet,
    settings_page,
    recipe,
    template,
    component_category,
    doc,

    /// The field of `Feature` it goes in.
    pub fn field(self: Kind) []const u8 {
        return switch (self) {
            .command => "commands",
            .sheet => "sheets",
            .settings_page => "settings",
            .recipe => "recipes",
            .template => "templates",
            .component_category => "components",
            .doc => "doc or more_docs",
        };
    }

    /// How a person says it.
    pub fn says(self: Kind) []const u8 {
        return switch (self) {
            .command => "the / command",
            .sheet => "the sheet",
            .settings_page => "the settings page",
            .recipe => "the recipe",
            .template => "the template or example game",
            .component_category => "the component category",
            .doc => "the document",
        };
    }
};

/// The row `name` belongs to, or null.
pub fn ownerOf(kind: Kind, name: []const u8) ?*const Feature {
    for (all) |*feature| {
        const names = switch (kind) {
            .command => feature.commands,
            .sheet => feature.sheets,
            .settings_page => feature.settings,
            .recipe => feature.recipes,
            .template => feature.templates,
            .component_category => feature.components,
            .doc => {
                if (std.mem.eql(u8, feature.doc.file, name)) return feature;
                for (feature.more_docs) |section| {
                    if (std.mem.eql(u8, section.file, name)) return feature;
                }
                continue;
            },
        };
        for (names) |pattern| {
            if (covers(pattern, name)) return feature;
        }
    }
    return null;
}

/// Something that is no feature of its own, and why.
pub const NoFeature = struct {
    kind: Kind,
    name: []const u8,
    reason: []const u8,
};

/// What belongs to no row. Short: most new things belong to a row that is there.
pub const no_feature = [_]NoFeature{
    .{ .kind = .command, .name = "ui-dump", .reason = "measures the editor's own layout, for people who work on zigame" },
    .{ .kind = .doc, .name = "ARCHITECTURE.md", .reason = "how zigame is built, for people who work on it" },
    .{ .kind = .doc, .name = "FEATURES.md", .reason = "this list itself, as a page" },
};

/// Whether `no_feature` has it.
pub fn isNoFeature(kind: Kind, name: []const u8) bool {
    for (no_feature) |entry| {
        if (entry.kind == kind and std.mem.eql(u8, entry.name, name)) return true;
    }
    return false;
}

/// What a test prints for something nobody described: the name, and what to do
/// about it.
pub fn writeUnclaimed(writer: *std.Io.Writer, kind: Kind, name: []const u8) std.Io.Writer.Error!void {
    try writer.print(
        \\{s} "{s}" is in no row of src/project/features.zig, so nobody who asks what zigame can do hears of it.
        \\  Part of a feature that has a row: add "{s}" to that row's `{s}`.
        \\  A feature of its own: copy the row nearest to it and change its words ("A new row, in a minute", at the top of the file).
        \\  No feature for a person: one line in `no_feature`, with the reason.
        \\
    , .{ kind.says(), name, name, kind.field() });
}

fn rows(comptime keys: Keys) []const Feature {
    const mod = keys.mod;
    return &[_]Feature{
        // ── Make a game ─────────────────────────────────────────────────────
        .{
            .key = "describe",
            .name = "Make a game from your idea",
            .area = .make,
            .what = "Say what game you want, a rough idea will do. The agent makes a first version you can play, asks which way to go, then builds the whole game: the look, the levels, the sound, the menus. How long that takes depends on the game and on your agent.",
            .how = "Write it in the chat and press Enter. One or two sentences are enough to begin.",
            .needs = &.{.agent},
            .ask = "Make a top-down game where I'm a fox collecting mushrooms in a forest.",
            .also = "make a whole complete game create build idea start begin prompt tell describe story design genre rpg puzzle shooter horror generate vibe now visual novel chess board card strategy adventure simulator long tower defense defence farming farm survival sandbox tycoon rhythm idle roguelike stealth quiz quest quests clone remake talk speak",
            .doc = .{ .file = "GAME_QUALITY.md", .heading = "How to get there" },
            .more_docs = &.{.{ .file = "EDITOR.md", .heading = "The chat" }},
            .recipes = &.{ "first_look", "real_game" },
        },
        .{
            .key = "templates",
            .name = "Templates and finished example games",
            .area = .make,
            .what = "Begin with an empty scene, a small game to grow, or a copy of one of six finished games: a fighter, a planet to dig, a wall held against thousands, a forest, a climb and a truck to load.",
            .how = "On the first screen (start zigame without a project), New project picks a template and Examples opens a copy of a finished game.",
            .ask = "Which of zigame's example games is closest to my idea?",
            .also = "template sample example demo starter start create a new blank project look at learn from finished try someone elses others",
            .doc = .{ .file = "TEMPLATES.md", .heading = "Examples — finished small games to open as a copy" },
            .more_docs = &.{.{ .file = "EDITOR.md", .heading = "The first screen" }},
            .templates = &.{
                "empty",     "sandbox3d",  "platformer", "top_down_2d", "platformer_game", "mushroom_forest", "sky_climb", "afterimage", "seedworld",
                "swarmfall", "knockabout",
            },
        },
        .{
            .key = "levels",
            .name = "Levels and saved games",
            .area = .make,
            .what = "A game of many scenes: levels in an order, doors from one to the next, a level select, progress that is kept, and saved games a player can load again.",
            .how = "/scenes lists every scene: open, make, copy or rename one, and choose the one the game starts on.",
            .opens = .{ .sheet = "scenes" },
            .ask = "Add a second level that opens when the first is finished, and keep the player's progress.",
            .also = "level select stage stages map next another add more scene scenes players save their game saving progress unlock slot slots load savegame",
            .doc = .{ .file = "PROJECT_FORMAT.md", .heading = "Levels and progression" },
            .more_docs = &.{ .{ .file = "PROJECT_FORMAT.md", .heading = "Saves" }, .{ .file = "PROJECT_FORMAT.md", .heading = "Several scenes at once" } },
            .commands = &.{
                "scenes",          "list_scenes",      "load_scene", "save_scene", "create_scene", "duplicate_scene", "rename_scene",   "delete_scene",
                "set_start_scene", "set_active_scene", "save_game",  "load_game",  "list_saves",   "get_progress",    "reset_progress", "start_level",
            },
            .sheets = &.{"scenes"},
            .recipes = &.{"finished_game"},
            .components = &.{ "Scene", "Game" },
        },
        .{
            .key = "behaviours",
            .name = "Coins, doors, enemies and traps, ready-made",
            .area = .make,
            .what = "Pickups, doors and switches, timers, moving platforms, damage, checkpoints and score are parts you put on an object; a row on it says what happens when. Their numbers, as how much a trap hurts or how fast it moves, make the game easier or harder.",
            .how = "Click an object, press I for the drawer, then Add component, Behaviour.",
            .ask = "Make the red key open the door at the end of the corridor.",
            .also = "coin coins pick up pickup item items collect collectible inventory key lock locked door open opens switch lever trigger zone touch happen happens player walks into spike lava trap checkpoint score timer moving platform elevator interact event heart hearts health hit hits lose countdown count gun guns weapon weapons shoot shooting bullet bullets potion potions difficulty difficult easy easier hard harder strong weak balance",
            .doc = .{ .file = "PROJECT_FORMAT.md", .heading = "Reactions" },
            .more_docs = &.{.{ .file = "PROJECT_FORMAT.md", .heading = "Variables" }},
            .commands = &.{ "vars", "get_variables", "set_variable" },
            .recipes = &.{"behaviours"},
            .components = &.{"Behaviour"},
        },
        .{
            .key = "screens",
            .name = "Menus, health bars and other screens",
            .area = .make,
            .what = "Title screens, pause menus, health bars, options and credits, in one theme of colours and fonts for the whole game.",
            .how = "/screens opens one to edit: click a part of it and drag it. /theme changes the colours and the font of all of them, /screen_check names what is cut off or overlaps.",
            .opens = .{ .sheet = "screens" },
            .ask = "Give the game a title screen, a pause menu and a health bar.",
            .also = "main menu title start options health bar healthbar hud ui gui interface button buttons text label font fonts letters score loading screen popup window leaderstats stats badge badges win speech bubble shop buy minimap map name names head nametag crosshair highscore highscores scoreboard corner",
            .doc = .{ .file = "UI.md", .heading = "Screens" },
            .more_docs = &.{ .{ .file = "UI.md", .heading = "Theme" }, .{ .file = "HUD.md", .heading = "The `Label` component" }, .{ .file = "ASSETS.md", .heading = "Fonts" } },
            .commands = &.{ "screens", "get_screens", "show_screen", "hide_screen", "screen_check", "screen_layout", "theme", "get_theme", "set_theme", "list_fonts" },
            .sheets = &.{ "screens", "theme" },
            .recipes = &.{"screens"},
            .components = &.{"UI"},
        },
        .{
            .key = "bags",
            .name = "Bags, shops and long lists",
            .area = .make,
            .what = "Lists and grids of thousands of things that scroll, sort and filter, things to drag from slot to slot, a field to type in, tabs, sliders, tips and questions. A bag or a map goes where the player puts it, and stays there.",
            .how = "Ask for one. It is made of ready parts in the game's own look, and works with a mouse, a finger, the keyboard and a controller. Its rows come from a script's table or from a data file. /screens opens it to edit.",
            .needs = &.{.agent},
            .opens = .{ .sheet = "screens" },
            .ask = "Make a bag with twenty slots, and let me drag the sword into my hand.",
            .also = "inventory backpack bag shop merchant trade auction list grid table scroll scrolling scrollbar drag dragging drop slot slots equip equipment item items stack search sort filter text tab slider dropdown checkbox toggle tooltip tooltips right click context menu yes no confirm hotbar action bar cooldown cooldowns buffs",
            .doc = .{ .file = "UI.md", .heading = "Lists" },
            .more_docs = &.{
                .{ .file = "UI.md", .heading = "Typing" },
                .{ .file = "UI.md", .heading = "Drag and drop" },
                .{ .file = "UI.md", .heading = "Windows a player arranges" },
                .{ .file = "UI.md", .heading = "Menus and questions" },
            },
            .since = "1.1",
        },
        .{
            .key = "films",
            .name = "Cutscenes with cameras, actors and sound",
            .area = .make,
            .what = "Cameras that cut and glide from shot to shot, characters that act, sounds, subtitles and fades, all on one time line. The player can skip it, and in a match everybody sees it together.",
            .how = "Say it shot by shot, as you would tell a film: the agent writes the time line and looks at its pictures. /play_timeline and its name plays one, /timeline_strip shows its moments side by side. A scene, a trigger or a script starts it. The editor has no sheet to move a shot by hand.",
            .needs = &.{.agent},
            .ask = "Begin the level with a film: the gate opens, and the guard turns to me.",
            .also = "cutscene cutscenes cut scene scenes cinematic cinematics movie intro outro ending timeline sequence sequencer shot shots angle dolly pan close-up closeup director actor act keyframe keyframes letterbox bars fade black story",
            .doc = .{ .file = "STORY.md", .heading = "Time lines" },
            .more_docs = &.{ .{ .file = "STORY.md", .heading = "Cameras" }, .{ .file = "STORY.md", .heading = "Shots in words" } },
            .commands = &.{ "get_timeline", "set_timeline", "timeline_strip", "play_timeline" },
            .recipes = &.{"story"},
            .since = "1.1",
        },
        .{
            .key = "talks",
            .name = "Conversations with choices, and quests",
            .area = .make,
            .what = "Somebody to talk to, with a picture of whoever speaks and answers that change the game; and quests that count their own steps and show the next one in a corner.",
            .how = "Ask for one: the agent writes a small file that says who speaks and where each answer leads. It comes up in the game's own look, and the keys, the mouse or a controller pick an answer. zigame check names an answer that leads nowhere.",
            .needs = &.{.agent},
            .ask = "Let me talk to the guard, and give me a quest to find the lost key.",
            .also = "dialogue dialogues dialog conversation talk talking speak npc choice answer branching tree quest quests mission missions objective objectives task tasks tracker journal questgiver villager character story lore",
            .doc = .{ .file = "STORY.md", .heading = "Talk" },
            .more_docs = &.{.{ .file = "STORY.md", .heading = "Quests" }},
            .since = "1.1",
        },
        .{
            .key = "translate",
            .name = "A game in several languages",
            .area = .make,
            .what = "The words of a game stand in one file, and each more language in a file beside it. The game begins in the language of the player's computer, if it speaks that one, and its options can have a choice.",
            .how = "Ask for a translation: the agent writes strings.json, and strings.de.json for German. zigame check names the lines one lacks. The editor and /help are in English; to the agent you can write in your own language.",
            .needs = &.{.agent},
            .ask = "Translate the game into Spanish, and let the player choose the language.",
            .also = "translate translated translation translations language languages localize localise localization localisation spanish french german italian portuguese japanese chinese russian polish korean english",
            .doc = .{ .file = "UI.md", .heading = "In more than one language" },
            .more_docs = &.{.{ .file = "UI.md", .heading = "The strings table" }},
            .commands = &.{ "get_strings", "set_string" },
            .since = "1.1",
        },
        .{
            .key = "place",
            .name = "Add, move and change objects by hand",
            .area = .make,
            .what = "Click something in the picture and drag its handles to move it, turn it or make it bigger, or type its numbers. A list shows every object of the scene.",
            .how = "Click it: W, E and R give handles to move, turn and scale, " ++ mod ++ " held while you drag snaps to steps, Delete removes it. I opens the drawer with the list of objects and every value of the one you picked. /spawn and a name adds one.",
            .ask = "Put ten trees around the pond, each a little different.",
            .also = "add object put insert move place delete remove erase drag gizmo handle rotate turn scale resize size bigger smaller position select selection inspector hierarchy outliner properties details panel tree duplicate copy paste snap snapping grid align viewport cube box scene editor",
            .doc = .{ .file = "EDITOR.md", .heading = "The preview" },
            .commands = &.{
                "new",           "spawn",  "set",                   "set_component",       "remove_component",       "rename",            "destroy",           "duplicate",
                "reparent",      "move",   "rotate",                "scale",               "transform",              "aim",               "look_at",           "place",
                "edit_entities", "select", "get_selection",         "list_entities",       "get_entity",             "get_entities",      "get_schema",        "list_tag_colors",
                "set_tag_color", "camera", "list_camera_bookmarks", "set_camera_bookmark", "delete_camera_bookmark", "get_snap_settings", "set_snap_settings",
            },
            .sheets = &.{"camera"},
            .settings = &.{"snap"},
            .components = &.{ "Transform", "General" },
        },
        .{
            .key = "prefabs",
            .name = "One object, used in many places",
            .area = .make,
            .what = "Turn an object into a prefab and use it as often as you like. Change the prefab and every one of them changes with it.",
            .how = "/prefabs lists them: drag one onto the picture, or make one from what you selected.",
            .opens = .{ .sheet = "prefabs" },
            .ask = "Make the crate a prefab and put twenty of them in the warehouse.",
            .also = "prefab prefabs reuse same instance instances blueprint class many places change all at once",
            .doc = .{ .file = "PROJECT_FORMAT.md", .heading = "Prefabs" },
            .commands = &.{ "prefabs", "list_prefabs", "make_prefab", "instantiate", "apply_prefab", "revert_overrides" },
            .sheets = &.{"prefabs"},
            .recipes = &.{"prefabs"},
            .components = &.{"Prefab"},
        },
        .{
            .key = "copies",
            .name = "Hundreds of copies from one object",
            .area = .make,
            .what = "A spawner fills a box, a grid, a ring or a line with five or five hundred copies, each with its own size and colour if you like, and the scene still holds one object.",
            .how = "Click an object, press I, then Add component, Behaviour, Spawner. Its card picks the layout, how many, and what varies.",
            .ask = "Drop 500 coloured balls into the arena.",
            .also = "many hundred hundreds ring circle row line grid array scatter repeat pattern fence spread",
            .doc = .{ .file = "PROJECT_FORMAT.md", .heading = "Spawners: one entity, many copies" },
            .since = "1.1",
            .commands = &.{ "spawn_now", "unpack_spawner" },
        },
        .{
            .key = "model_copies",
            .name = "Thousands of one model, each where you put it",
            .area = .make,
            .what = "One object in the scene holds up to a million copies of a model, each at its own place, turned and sized as you like. You can walk on them, and characters who find their own way go around them.",
            .how = "Select an object, then Add component, Rendering, Model Scatter, and name a model. Place by hand on its card: a click puts one down, and with Shift it takes one away. For a wood or a field, ask.",
            .ask = "Set forty gravestones in crooked rows behind the chapel, and let nobody walk through them.",
            .also = "rocks stones boulders gravestones place placing click paint brush instances instancing instanced scatter foliage model solid",
            .doc = .{ .file = "RENDERING.md", .heading = "Many copies of a model" },
            .more_docs = &.{.{ .file = "PHYSICS.md", .heading = "Solid copies of a model" }},
            .since = "1.1",
            .commands = &.{ "list_copies", "edit_copies" },
        },
        .{
            .key = "scripts",
            .name = "Your own rules, in code",
            .area = .make,
            .what = "Lua scripts for what the ready-made parts don't do; a script you save counts in the running game at once. A heavy loop can move to Zig, once its compiler is on this computer, and a project can give the agent tools of its own.",
            .how = "Scripts are text files in the project's scripts folder. The agent writes them; you can too, in any text editor.",
            .ask = "Write a script that makes the lantern flicker when a ghost is near.",
            .also = "write read see learn code coding script scripts scripting lua programming logic rules custom function own tool tools extend native zig library coroutine coroutines",
            .doc = .{ .file = "SCRIPTING.md", .heading = "Attaching a script" },
            .more_docs = &.{ .{ .file = "PROJECT_FORMAT.md", .heading = "Native code" }, .{ .file = "PROJECT_FORMAT.md", .heading = "Project tools" } },
            .commands = &.{ "eval", "lua", "run_lua", "native", "build_native", "tools", "list_project_tools", "tool", "call_project_tool" },
            .recipes = &.{"native"},
            .components = &.{"Scripting"},
        },
        .{
            .key = "physics",
            .name = "Things that fall, roll and collide",
            .area = .make,
            .what = "Physics in 3D (Jolt) or 2D (Box2D): gravity, bouncing, hinges and springs, and characters that climb steps and ride moving platforms.",
            .how = "An object takes part with a RigidBody and a Collider (Add component, Physics). Settings → Physics sets the gravity and what collides with what.",
            .opens = .{ .settings = .{ .page = "physics" } },
            .ask = "Stack some crates on the ramp so that they tumble down when I press Play.",
            .also = "physics gravity fall falling down drop bounce bouncy collide collision collider rigidbody rigid mass weight push force joint hinge water buoyancy floor ground through floating",
            .doc = .{ .file = "PHYSICS.md", .heading = "Components" },
            .commands = &.{ "get_physics_settings", "set_physics_settings" },
            .settings = &.{"physics"},
            .components = &.{"Physics"},
        },
        .{
            .key = "character",
            .name = "A hero who walks and jumps",
            .area = .make,
            .what = "A character you steer: seen from the side, from above, over the shoulder or through their eyes. They climb steps and slopes and ride moving platforms, and a jump pressed a moment too early or too late still counts.",
            .how = "Ask for one, or begin with the platformer or the top_down_2d template. By hand: Add component, Physics, CharacterBody, then Behaviour, PlayerController; its numbers set the speed, the jump and the feel.",
            .needs = &.{.agent},
            .ask = "Make a hero who runs and jumps, and let me try how high is right.",
            .also = "character player hero avatar walk walking run running move moving movement jump jumps jumping double crouch crouching climb dash sprint speed faster steer control wasd platformer obby parkour side scroller",
            .doc = .{ .file = "PHYSICS.md", .heading = "`CharacterBody`" },
            .more_docs = &.{ .{ .file = "PHYSICS.md", .heading = "Driving a character" }, .{ .file = "TEMPLATES.md", .heading = "`platformer`" } },
        },
        .{
            .key = "vehicles",
            .name = "Cars, motorbikes, tanks and boats",
            .area = .make,
            .what = "Vehicles to drive, with suspension, tyres and an engine, and water that things float in; a boat's engine is a small script, and so is anything that flies.",
            .how = "Ask for one. By hand: Add component, Physics, then Vehicle, or Buoyancy for the water.",
            .needs = &.{.agent},
            .ask = "Make a small car I can drive around the island.",
            .also = "car cars drive driving race racing racer kart truck wheel wheels tire tires boat ship float floats steering suspension airplane airplanes aircraft helicopter fly flies flying",
            .doc = .{ .file = "PHYSICS.md", .heading = "`Vehicle`" },
            .more_docs = &.{.{ .file = "PHYSICS.md", .heading = "`Buoyancy`" }},
        },
        .{
            .key = "bodies",
            .name = "Ragdolls, ropes, cloth and things that break",
            .area = .make,
            .what = "Characters that go limp, hands that grab, ropes, clothes that move with the body, and walls that fall into pieces.",
            .how = "Ask for one. /make_ragdoll puts a ragdoll in the scene, and Play drops it.",
            .needs = &.{.agent},
            .ask = "Let the guard go limp when a barrel hits.",
            .also = "ragdoll ragdolls cloth cape flag curtain rope chain break breaks breakable destroy destroyable destructible destruction wall walls building shatter smash wind limp dead soft",
            .doc = .{ .file = "PHYSICS.md", .heading = "The physics kit" },
            .more_docs = &.{ .{ .file = "PHYSICS.md", .heading = "Ragdolls" }, .{ .file = "CLOTH.md", .heading = "How it works" } },
            .commands = &.{ "make_ragdoll", "break_now", "ragdoll_pose", "cloth_stats" },
        },
        .{
            .key = "falls",
            .name = "Characters that fall, lie there and get up",
            .area = .make,
            .what = "A character with a skeleton goes limp where it is hit, falls over what is in its way, lies there and gets up again. A push that does not knock it down rocks the part it meets.",
            .how = "Ask for it. By hand: Add component, Animation, then Ragdoll, on a character whose model has a skeleton.",
            .needs = &.{.agent},
            .ask = "Let the guard fall down the stairs when an arrow hits, and get up again.",
            .also = "ragdoll ragdolls die dies dead death dying body corpse corpses knock knocked down over limp collapse faint stagger flinch hit reaction reactions bullet shot limb limbs stumble sleep sleeping",
            .since = "1.1",
            .doc = .{ .file = "PHYSICS.md", .heading = "A character that falls" },
            .more_docs = &.{.{ .file = "PHYSICS.md", .heading = "A body from a skeleton" }},
            .commands = &.{ "make_body", "get_body", "ragdoll_stats" },
            .recipes = &.{"characters"},
        },
        .{
            .key = "enemies",
            .name = "Enemies that find you, and crowds of thousands",
            .area = .make,
            .what = "Enemies, guards and animals that find their own way to the player or along a patrol: around walls, up ladders, through doors and over gaps. And crowds of thousands that march on a target in waves.",
            .how = "Ask for them. By hand: Add component, Behaviour, NavAgent. /nav_report says why one stands still. The example game swarmfall shows a crowd of thousands.",
            .needs = &.{.agent},
            .ask = "Add wolves that chase me around the trees.",
            .also = "enemy zombie zombies monster monsters npc npcs villager ai chase follow hunt patrol pathfinding navmesh navigation path walk around crowd crowds horde army swarm thousands boss spawn spawns spawner spawning wave waves",
            .doc = .{ .file = "NAVIGATION.md", .heading = "Agents" },
            .more_docs = &.{ .{ .file = "SCALE.md", .heading = "The crowd (`src/crowd/`)" }, .{ .file = "SCRIPTING.md", .heading = "Shared modules, time, navigation, and app control" } },
            .commands = &.{ "crowd_*", "nav_*" },
            .recipes = &.{ "navigation", "crowds" },
        },
        .{
            .key = "fighting",
            .name = "Fighting games",
            .area = .make,
            .what = "Two fighters, rounds, combos and special moves, each move a line in a file, against a friend or somebody online; an opponent the computer plays is a script the agent adds.",
            .how = "Open the example game afterimage to play one, and ask the agent for your own.",
            .needs = &.{.agent},
            .ask = "Make a fighting game for two with a swordfighter and a wrestler.",
            .also = "fighting street fighter tekken mortal kombat smash combo combos hitbox versus beat em up duel",
            .doc = .{ .file = "FIGHTING.md", .heading = "The moveset file" },
            .commands = &.{"fighter_frames"},
            .recipes = &.{"fighting"},
            .components = &.{"Fighting"},
        },
        .{
            .key = "landscape",
            .name = "Mountains and valleys from a height map",
            .area = .make,
            .what = "Ground up to 8 × 8 km from a grey height picture or from noise, with rock on the steep parts, and grass, stones and trees that grow by rule. Trees and stones can stand in the way of whoever runs there.",
            .how = "Ask for it. A height map of your own is a 16-bit PNG or raw file in the project.",
            .needs = &.{.agent},
            .ask = "Make a valley with a river bed, grass on the flat ground and rock on the steep.",
            .also = "terrain mountain mountains hill hills valley island heightmap height map landscape ground grass tree trees forest bush foliage vegetation plants open world",
            .doc = .{ .file = "RENDERING.md", .heading = "Height maps" },
            .more_docs = &.{ .{ .file = "RENDERING.md", .heading = "Terrain and water" }, .{ .file = "RENDERING.md", .heading = "What grows on the ground" }, .{ .file = "PHYSICS.md", .heading = "What grows, solid" } },
            .since = "1.1",
            .recipes = &.{"landscape"},
        },
        .{
            .key = "planets",
            .name = "Planets and worlds from a seed",
            .area = .make,
            .what = "A round planet, or a piece of ground, grown from a number: walk all around it, dig into it, and find what the seed hid there; a script can heap ground up as well. A piece of it can be set into a landscape, for a cave in a hill. Large, but not endless.",
            .how = "Open the example game seedworld to walk on one, and ask the agent for your own.",
            .needs = &.{.agent},
            .ask = "Make a small planet with a ruin to find on it.",
            .also = "planet planets procedural procedurally generated random seed infinite endless open world minecraft voxel voxels block dig digging cave caves space galaxy big huge size",
            .doc = .{ .file = "PROCGEN.md", .heading = "The components" },
            .more_docs = &.{.{ .file = "PROCGEN.md", .heading = "A volume set into a height map" }},
            .commands = &.{ "planet_stats", "regenerate_region", "edit_planet" },
            .recipes = &.{"procgen"},
        },
        .{
            .key = "two_d",
            .name = "2D games",
            .area = .make,
            .what = "Sprites that move, tile maps, 2D physics, and lamps that light flat pictures. zigame has no paint tool: draw the pictures in another program and drop them in.",
            .how = "Say that the game is 2D. By hand: Add component, Rendering, then Sprite or Tilemap.",
            .needs = &.{.agent},
            .ask = "Build the first level from this tile sheet.",
            .also = "2d sprite sprites spritesheet sheet tile tiles tilemap tileset map pixel art draw drawing paint painting side scroller scrolling flat top down isometric",
            .doc = .{ .file = "RENDERING.md", .heading = "Sprites and tilemaps" },
            .more_docs = &.{.{ .file = "RENDERING.md", .heading = "2D lighting" }},
        },
        .{
            .key = "packages",
            .name = "Parts shared between projects",
            .area = .make,
            .what = "Enemies, scripts and prefabs of another project, or somebody else's, added by their git address and copied into yours. There is no store.",
            .how = "/add_package and the address adds one, or one that comes with zigame: zigame:coins. /packages lists the ones you have.",
            .needs = &.{.git},
            .opens = .{ .command = "packages" },
            .ask = "Make the enemies of this game a package I can use in my next one.",
            .also = "package packages plugin plugins addon addons extension extensions library reuse share another project projects",
            .doc = .{ .file = "PROJECT_FORMAT.md", .heading = "Packages" },
            .commands = &.{ "packages", "list_packages", "add_package", "update_package", "remove_package" },
        },

        // ── Look and sound ──────────────────────────────────────────────────
        .{
            .key = "blender",
            .name = "3D models made for your game, in Blender",
            .area = .look,
            .what = "The agent builds, colours and animates 3D models in Blender, shows you pictures of them on the way, and puts them in the game.",
            .how = "/blender finds Blender on this computer, or installs it (on a Mac, install it from blender.org first). Then ask for the model.",
            .needs = &.{ .blender, .agent },
            .opens = .{ .settings = .{ .page = "art_tools", .row = "blender" } },
            .ask = "Make a little robot for the hero, in the style of the game.",
            .also = "3d model models modelling modeling mesh meshes object objects furniture chair character make create build install download included rig need clothes outfit hat armor armour",
            .doc = .{ .file = "ASSETS.md", .heading = "The art pipeline" },
            .more_docs = &.{.{ .file = "ASSETS.md", .heading = "Setting up" }},
            .commands = &.{ "blender", "setup_blender", "blender_*", "art_check_*" },
            .settings = &.{"art_tools"},
            .recipes = &.{"art"},
        },
        .{
            .key = "tripo",
            .name = "Models from your pictures",
            .area = .look,
            .what = "A photo or a drawing becomes a 3D model with its colours, made by Tripo, an outside service. It is good at people, animals and other shapes that are hard to build.",
            .how = "Settings → Art tools takes your Tripo key. Then attach the picture and ask for the model: each one says first what it should cost, and waits for your yes, unless you told zigame not to ask. With Blender here (free) the agent also cleans it up.",
            .needs = &.{ .tripo, .agent },
            .opens = .{ .settings = .{ .page = "art_tools", .row = "tripo" } },
            .ask = "Make a 3D model from the picture I attached, with Tripo.",
            .also = "photo photos picture pictures image images draw drew drawn drawing sketch concept art turn into convert 3d 2d model models mesh generate generated generator ai scan character creature person animal face dog cat statue meshy tripo3d api key credits connect link",
            .doc = .{ .file = "ASSETS.md", .heading = "Tripo (on the person's own account)" },
            .commands = &.{"tripo_*"},
            .recipes = &.{"tripo"},
        },
        .{
            .key = "sounds",
            .name = "Sound effects and music made for the game",
            .area = .look,
            .what = "zigame makes its own sounds for jumps, coins, hits and explosions, and music by mood. Sounds come from where they happen, and each kind has its volume.",
            .how = "/sounds: pick a sound or a mood, move the sliders, Play to hear it, Save to keep it. Settings → Audio has the volumes.",
            .opens = .{ .sheet = "sound" },
            .ask = "Make calm music for the menu, and a sound for every jump and every coin.",
            .also = "sound sounds jump jumping hit coin explosion sfx effect effects audio music song songs soundtrack background theme loop volume loud louder quiet mute noise beat compose composer off",
            .doc = .{ .file = "AUDIO.md", .heading = "The sound designer — `/sounds`" },
            .more_docs = &.{ .{ .file = "AUDIO.md", .heading = "Making sounds and music" }, .{ .file = "AUDIO.md", .heading = "Buses" } },
            .commands = &.{ "sounds", "make_sound", "make_music", "play_sound", "get_buses", "set_bus_volume", "get_audio_settings", "set_audio_settings" },
            .sheets = &.{"sound"},
            .settings = &.{"audio"},
            .recipes = &.{"sound"},
            .components = &.{"Audio"},
        },
        .{
            .key = "art_style",
            .name = "An art style for your game",
            .area = .look,
            .what = "Realistic, low poly, toon, anime, comic, pixel art, painted or retro: one click gives the whole game that look, and Undo takes it off again.",
            .how = "/style shows them all: click one.",
            .opens = .{ .sheet = "style" },
            .ask = "Show me the game in a few art styles and let me pick one.",
            .also = "style styles look looks ugly pretty beautiful nice nicer better graphics cartoon cartoony cel shaded shading toon anime manga comic realistic photorealistic low poly lowpoly pixel retro ps1 painted watercolor stylized aesthetic real change",
            .doc = .{ .file = "RENDERING.md", .heading = "Art styles" },
            .more_docs = &.{.{ .file = "RENDERING.md", .heading = "Toon shading" }},
            .commands = &.{ "style", "get_art_style", "set_art_style" },
            .sheets = &.{"style"},
            .recipes = &.{ "art_style", "stylized" },
        },
        .{
            .key = "kits",
            .name = "Free 3D models, textures and sounds from the web",
            .area = .look,
            // Outside: https://kenney.nl/support, checked 2026-12-22
            // Outside: https://quaternius.com/faq.html, checked 2026-12-22
            // Outside: https://polyhaven.com/license, checked 2026-12-22
            .what = "The agent finds free kits (Kenney, Quaternius, Poly Haven and others), brings in the parts you need and writes down who made them. What these three give away is free in a game you sell, too.",
            .how = "Ask for what you need: each download is shown first and waits for your yes. A kit you have comes in as a folder or a .zip.",
            .needs = &.{.agent},
            .ask = "Find a free kit of trees and rocks that fits, and dress the forest with it.",
            .also = "3d free asset assets store marketplace pack packs download find search library models textures sounds music stock kenney quaternius poly haven cc0 credit credits artist attribution license licence",
            .doc = .{ .file = "ASSETS.md", .heading = "Importing a kit" },
            .more_docs = &.{ .{ .file = "ASSETS.md", .heading = "Fetching from the web" }, .{ .file = "ASSETS.md", .heading = "Credits and licences" } },
            .commands = &.{ "import_assets", "fetch_asset", "credit_asset" },
        },
        .{
            .key = "import",
            .name = "Your own 3D models, pictures, sounds and fonts",
            .area = .look,
            .what = "Drop a file on the picture and it is in the game: GLB, glTF, FBX and OBJ models, PNG and JPEG pictures (not PSD: save it as PNG), WAV and OGG sounds (not MP3), fonts and HDR skies.",
            .how = "Drag the file from its folder onto the picture. /assets shows every file of the project and where it is used. A model comes in too big or too small? Its Import settings, in the drawer, have a scale.",
            .opens = .{ .sheet = "assets" },
            .ask = "Import the model I attached and put it on the table.",
            .also = "import importing add own my character already file files drag drop upload load bring put fbx glb gltf obj blend png jpg jpeg svg psd photoshop format formats texture mp3 wav ogg music song font hdr content browser project folder voice acting narrator asset assets imported find small",
            .doc = .{ .file = "ASSETS.md", .heading = "Dropping a file on the picture" },
            .more_docs = &.{ .{ .file = "ASSETS.md", .heading = "What an import does" }, .{ .file = "ASSETS.md", .heading = "FBX and OBJ" } },
            .commands = &.{ "assets", "import_asset", "list_assets", "remove_file", "render_asset" },
            .sheets = &.{"assets"},
        },
        .{
            .key = "materials",
            .name = "Textures, glass, metal and other surfaces",
            .area = .look,
            .what = "What a thing is made of: its colour, its shine, a picture on it, glass, car paint, velvet, brushed metal, or a shader of your own, which is text: there is no shader graph.",
            .how = "Click the object, press I and change its Material (Add component, Rendering, Material). Its picture looks blurry? Set Filter to nearest under Import settings there.",
            .ask = "Make the bottle green glass and its lid brushed steel.",
            .also = "material texture textures put colour color paint painted shiny shine metal metallic gold glass transparent see through water wood stone brick surface shader shaders write reflection mirror rough smooth pbr blur sharp model",
            .doc = .{ .file = "RENDERING.md", .heading = "Materials" },
            .more_docs = &.{ .{ .file = "ASSETS.md", .heading = "Materials as files" }, .{ .file = "RENDERING.md", .heading = "Custom materials" } },
            .commands = &.{"make_texture"},
            .components = &.{"Rendering"},
        },
        .{
            .key = "surfaces",
            .name = "Bricks and stones that stand out",
            .area = .look,
            .what = "A flat wall or street gets real depth from a height map or a normal map: bricks stand out, joints sink in, and they shade each other. Up close it has grain, from afar nobody sees its pattern repeat, and its size can be given in metres.",
            .how = "Ask for it. By hand: click the object, press I and raise Depth in its Material, to 0.03 for cobbles. Close and far, below it, has the grain, the pattern and the metres.",
            .needs = &.{.agent},
            .ask = "Make the cobbles of the street stand out, and hide that their pattern repeats.",
            .also = "walls sticks sticking raised bump bumps bumpy relief displacement parallax brick stone cobblestone tiling texture ground seam seams stretched triplanar uv",
            .doc = .{ .file = "RENDERING.md", .heading = "Depth in a surface" },
            .more_docs = &.{.{ .file = "RENDERING.md", .heading = "Close and far" }},
            .since = "1.1",
        },
        .{
            .key = "creature",
            .commands = &.{"check_creature"},
            .name = "Check a model",
            .area = .look,
            .what = "Is my creature ready? Find holes, loose skin, sharp creases, bald spots and steps in the coat. See the faults in red from four sides and get questions for a fresh reviewer.",
            .how = "Ask for /check_creature assets/fox.glb or use check_creature with an entity to read its Fur maps. A .creature.json beside the model includes it in check.",
            .needs = &.{.agent},
            .ask = "Check my creature before I show it.",
            .also = "check model ready review inspect creature skinned mesh holes folds valleys faults bare bald seams proportions",
            .doc = .{ .file = "ASSETS.md", .heading = "Check a creature" },
            .since = "1.1",
        },
        .{
            .key = "fur",
            .name = "Fur on an animal",
            .area = .look,
            .what = "A coat follows a mesh as it moves. Pictures set the length, direction, colour, wetness and dirt of the hair.",
            .how = "On a MeshRenderer, choose Add component, Rendering, Fur. Set Length in metres and Layers for detail. In Lua use zigame.fur.raycast, then cut, brush, dye, wet, dirt or grow.",
            .needs = &.{.agent},
            .ask = "Give this creature a fluffy coat with short fur around the eyes.",
            .also = "plush fluff hair fur shell coat animal brush cut shorten wet water dirt mud dye",
            .doc = .{ .file = "RENDERING.md", .heading = "Fur" },
            .since = "1.1",
        },
        .{
            .key = "wear",
            .name = "Dirt, rust, moss, snow and puddles on things",
            .area = .look,
            .what = "One object or a whole street gets dirty, rusty, mossy, dusty, wet or snowy, a little or all over. Snow lies on top, water stands in the low places, edges are rubbed bare, and nobody has to paint where. It can change while the game plays.",
            .how = "Ask for it. By hand: Add component, Rendering, SurfaceWear, on one object or on the one that holds a whole place; its numbers are in the drawer.",
            .needs = &.{.agent},
            .ask = "Let the street get wet in the rain, until puddles stand on the cobbles.",
            .also = "wear worn old aged ruined abandoned dirty grime mud muddy rusted dust wet wetness rain raining puddle snowy winter roof roofs street streets scratch scratches scratched edge edges weathered weathering",
            .doc = .{ .file = "RENDERING.md", .heading = "Wear" },
            .since = "1.1",
        },
        .{
            .key = "water",
            .name = "Clear water, with foam, rings and splashes",
            .area = .look,
            .what = "A lake or a sea that is clear at the shore and blue where it is deep, with foam, wet sand and light playing on its floor. Whoever wades or falls in makes rings and splashes, and a camera can go under. Boats ride its waves, a tide comes and goes, and it can have a look of its own.",
            .how = "Ask for it. By hand: Add component, Rendering, Water, and raise its Clarity: 1 for a pond, 4 for a lake, 15 for a warm sea. Things float on it with Physics, Buoyancy, Follow Water beside it.",
            .needs = &.{.agent},
            .ask = "Make the lake clear at its shore, and let the hero wade in up to the knees.",
            .also = "water sea ocean lake river pond pool shore beach wave waves foam surf ripple ripples ring rings splash splashes wade wading swim underwater caustics wet sand boat clear deep tide flood current drift storm rocks rocking",
            .doc = .{ .file = "RENDERING.md", .heading = "Water one sees into" },
            .more_docs = &.{ .{ .file = "RENDERING.md", .heading = "How high it is" }, .{ .file = "RENDERING.md", .heading = "Water of your own" }, .{ .file = "PHYSICS.md", .heading = "`Buoyancy`" } },
            .since = "1.1",
        },
        .{
            .key = "decals",
            .name = "Posters, cracks and stains, lit like the rest",
            .area = .look,
            .what = "A sign, road paint, a bullet hole or oil lies across bricks, steps or two crates at once, with bumps and shine of its own. A number on a car goes where the car goes, and stays off the road.",
            .how = "Ask for it. By hand: Add component, Rendering, Decal, choose its Texture and turn on Lit. It lies on what is below it: turn it to put it on a wall.",
            .needs = &.{.agent},
            .ask = "Put a torn poster on the brick wall, and oil stains on the garage floor.",
            .also = "decal poster sticker stickers label logo wall graffiti blood scorch burn mark marks footprint footprints tire tyre markings painted numbers projected",
            .doc = .{ .file = "RENDERING.md", .heading = "Decals" },
            .since = "1.1",
        },
        .{
            .key = "light",
            .name = "Sun, sky, fog, lamps and shadows",
            .area = .look,
            .what = "A sky of one colour, of several, from a real photo, or one that goes from dawn to a night with moon and stars by itself, with the light it throws, fog, lamps and shadows.",
            .how = "/set_environment noon, sunset or night changes the hour at once; ask for anything finer.",
            .needs = &.{.agent},
            .ask = "Make it a foggy evening with warm light in the windows.",
            .also = "light lights lighting lamp torch dark darker bright brighter night day daytime sunset sunrise evening sun moon sky skybox fog foggy mist shadow shadows time horror mood background",
            .doc = .{ .file = "RENDERING.md", .heading = "Environment" },
            .more_docs = &.{ .{ .file = "RENDERING.md", .heading = "The full sky" }, .{ .file = "RENDERING.md", .heading = "Shadows" } },
            .commands = &.{ "get_environment", "set_environment" },
        },
        .{
            .key = "air",
            .name = "Light shafts, mist and haze",
            .area = .look,
            .what = "Fog that light shines through: sunbeams in a church window, a cone under a street lamp, haze that the wind carries, mist that lies over one pond.",
            .how = "Turn on Air in the scene's Environment, or ask for it. An object with a FogVolume is mist in one place. How fine all of it is drawn: Settings → Rendering, Air quality.",
            .opens = .{ .settings = .{ .page = "rendering", .row = "air_quality" } },
            .needs = &.{.agent},
            .ask = "Let the sun fall through the church windows in shafts.",
            .also = "sunbeam sunbeams beam beams ray rays god godrays volumetric volumetrics dust dusty misty hazy foggy smoky swamp cave atmosphere",
            .doc = .{ .file = "RENDERING.md", .heading = "Air that light shines through" },
            .since = "1.1",
        },
        .{
            .key = "weather",
            .name = "Clouds, rain, snow and storms",
            .area = .look,
            .what = "Clouds that drift and throw shadows, and weather that comes and goes: rain, snow, fog, a sandstorm, a storm with lightning and thunder. The ground gets wet and white, a roof keeps it dry, and you hear it.",
            .how = "/weather rain brings it over some seconds, /weather ls says what it is now. Clouds alone: add Clouds to the scene's sky.",
            .ask = "Let a storm come up over the village, with lightning, and clear up again.",
            .also = "weather cloud clouds cloudy overcast sky rain rainy raining snow snowy snowing winter storm stormy thunder thunderstorm lightning sandstorm desert sand puddle puddles wet",
            .doc = .{ .file = "RENDERING.md", .heading = "Weather" },
            .more_docs = &.{ .{ .file = "RENDERING.md", .heading = "Clouds" }, .{ .file = "RENDERING.md", .heading = "Lightning" } },
            .commands = &.{"weather"},
            .recipes = &.{"weather"},
            .since = "1.1",
        },
        .{
            .key = "wind",
            .name = "Wind in cloth, smoke and plants",
            .area = .look,
            .what = "The weather's wind blows through the whole scene: flags and capes flutter, smoke drifts, and grass and trees that grow by rule lean and sway in the gusts.",
            .how = "Give the scene a Weather and set its wind. Weather Wind on a TerrainScatter rule says how much its plants give way.",
            .needs = &.{.agent},
            .ask = "Make a strong wind blow over the meadow and the flags.",
            .also = "wind windy breeze gust gusts blow blowing sway swaying flag flags cape cloth smoke",
            .doc = .{ .file = "RENDERING.md", .heading = "Weather" },
            .since = "1.1",
        },
        .{
            .key = "night_lights",
            .name = "Lamps that come on at dusk",
            .area = .look,
            .what = "Street lamps and windows light up by themselves when the sun goes down, not all at the same moment, and in a dark storm too if you like.",
            .how = "Ask for it. By hand: add NightLight to an object that has a Light or a glowing material.",
            .needs = &.{.agent},
            .ask = "Let the street lamps and windows come on at dusk.",
            .also = "lamp lamps lantern street light lights window windows night evening dusk dawn automatic switch",
            .doc = .{ .file = "RENDERING.md", .heading = "Lamps at dusk" },
            .since = "1.1",
        },
        .{
            .key = "shadows",
            .name = "Shadows from many lamps, and under small things",
            .area = .look,
            .what = "Up to 64 lamps and spots throw a shadow at once, the ones that matter most in the picture first. A fine shadow where a cup or a foot touches the ground keeps things from looking as if they float.",
            .how = "Ask for it. By hand: Shadow Lights and Contact Shadows in the scene's Environment. A scene starts with eight lamps and eight spots that throw one, and with Bounced Light on one that has more gets up to sixteen.",
            .needs = &.{.agent},
            .ask = "Give every torch in the crypt its own shadow.",
            .also = "many shadow light lights torch torches candle candles spotlight spotlights cast casts casting missing floats floating contact occlusion",
            .doc = .{ .file = "RENDERING.md", .heading = "More lights with shadows" },
            .more_docs = &.{ .{ .file = "RENDERING.md", .heading = "Contact shadows" }, .{ .file = "RENDERING.md", .heading = "Kept shadow maps" } },
            .since = "1.1",
        },
        .{
            .key = "bounced_light",
            .name = "Light that bounces off walls and floors",
            .area = .look,
            .what = "Light goes on from what it falls on: a window lights the whole room, a red wall tints the white one beside it, a cave is dark deep inside. It follows doors that open and lamps that go out. Nothing to place, nothing to bake, and no ray tracing card needed.",
            .how = "Ask for it. By hand: Bounced Light in the scene's Environment, medium to begin with. A new scene has it off. With it on, a room without a window or a lamp is dark, as a real one is. What glows and is smaller than about a computer screen, as a strip or a bulb, needs a Light beside it.",
            .needs = &.{.agent},
            .ask = "Let the daylight from the window light the whole room.",
            .also = "global illumination gi indirect realistic lighting rays raytracing raytraced rtx lumen bounce bouncing corners colour color bleeding baked baking lightmap lightmaps probe probes indoor indoors inside interior rooms",
            .doc = .{ .file = "RENDERING.md", .heading = "Bounced light" },
            .more_docs = &.{ .{ .file = "RENDERING.md", .heading = "Path tracing" }, .{ .file = "RENDERING.md", .heading = "The scene rays are traced through" } },
            .since = "1.1",
        },
        .{
            .key = "effects",
            .name = "Glow, colour and film effects over the picture",
            .area = .look,
            .what = "Bloom, colour grading, dark corners, film grain, smooth edges and more, for the whole game or for one camera.",
            .how = "Settings → Rendering has them for the whole game. A camera can have its own.",
            .opens = .{ .settings = .{ .page = "rendering" } },
            .ask = "Give the night scenes a soft glow and colder colours.",
            .also = "effect effects post processing postprocessing bloom glow glowing glowy colour color colors grading lut vignette blur depth field antialiasing anti aliasing jagged edges pixelated grain filter vhs crt",
            .doc = .{ .file = "RENDERING.md", .heading = "Post-processing" },
            .commands = &.{ "get_rendering_settings", "set_rendering_settings" },
            .settings = &.{"rendering"},
        },
        .{
            .key = "screen_shader",
            .name = "An effect of your own over the whole picture",
            .area = .look,
            .what = "Ink lines, mist, old film or anything else a short shader can draw over the finished picture. A script can change its numbers in every frame.",
            .how = "Select the camera and name a WGSL file of your project in its Post Process, under Shader. Or ask for the look you want.",
            .needs = &.{.agent},
            .ask = "Draw dark ink lines around everything, and let them fade out in the distance.",
            .also = "screen shader wgsl fullscreen full screen custom effect outline outlines ink line lines edge edges mist haze pencil sketch drawing comic pixel dither shader post processing picture",
            .doc = .{ .file = "RENDERING.md", .heading = "Screen shaders" },
            .since = "1.1",
        },
        .{
            .key = "particles",
            .name = "Explosions, fire, smoke and magic",
            .area = .look,
            .what = "Blasts, flames, smoke, spells, portals, hits, falling leaves and snow. Each is one file with its flames, its light, its sound and its shake. Forty are ready, and a sentence makes another.",
            .how = "Ask for one, or type /make_effect and a sentence. By hand: + (Add an entity) in the drawer, then Effect: a fire that burns at once, until its Effect field names another.",
            .needs = &.{.agent},
            .ask = "Put a campfire in the clearing, and sparks where the sword hits metal.",
            .also = "particle particles effect effects vfx explosion explosions explode blast fire flame smoke spark sparks rain raining snow snowing dust leaves magic spell heal portal campfire torch fireworks trail trails lightning storm glowing",
            .doc = .{ .file = "EFFECTS.md", .heading = "Making one" },
            .more_docs = &.{.{ .file = "RENDERING.md", .heading = "Particles" }},
            .since = "1.1",
            .commands = &.{ "effects", "make_effect", "effect_strip", "bake_effect" },
            .components = &.{"Effects"},
        },
        .{
            .key = "cues",
            .name = "An effect, a sound and a move in one cue",
            .area = .look,
            .what = "One small file says what a hit, a jump or a spell is like: its effect, its sound and the move a character makes. The game starts all of it with one line. In an online match everybody who is near enough sees and hears it.",
            .how = "Ask for one. /play_cue and its name shows it in the game that is running.",
            .needs = &.{.agent},
            .ask = "When the sword hits, show sparks, play a clang and make the enemy flinch.",
            .also = "cue cues together one shot impact feedback juice juicy",
            .since = "1.1",
            .doc = .{ .file = "SCRIPTING.md", .heading = "Cues" },
            .more_docs = &.{.{ .file = "PROJECT_FORMAT.md", .heading = "Cues" }},
            .commands = &.{"play_cue"},
        },
        .{
            .key = "animation",
            .name = "Characters that walk, run and fight",
            .area = .look,
            .what = "Plays a model's animations, blends one into the next, runs several at once (legs walk while arms swing a sword), and changes between them by rules you see as a graph.",
            .how = "/graph draws the rules of the character you selected as boxes and arrows, lit while the game plays.",
            .opens = .{ .sheet = "state-graph" },
            .ask = "Make the hero walk, run and jump with the animations in the model.",
            .also = "animate animated animation animations walk walking cycle run running idle mixamo skeleton skeletal rig rigged bones clip clips blend blending state machine animator tree attack sit sits sitting pose poses",
            .doc = .{ .file = "RENDERING.md", .heading = "Animation" },
            .more_docs = &.{.{ .file = "EDITOR.md", .heading = "The state graph" }},
            .commands = &.{ "graph", "animation_states", "animation_graph", "bake_vat" },
            .sheets = &.{"state-graph"},
            .recipes = &.{"animation"},
            .components = &.{"Animation"},
        },
        .{
            .key = "limbs",
            .name = "Hands and feet that touch what they should",
            .area = .look,
            .what = "Feet stand on stairs and slopes, hands reach and hold a wall, a ledge or a rung, the body follows and the head looks.",
            .how = "Ask for it. The character needs a model with a skeleton.",
            .needs = &.{.agent},
            .ask = "Let the hero climb the rock wall, with hands and feet on the holds.",
            .also = "ik inverse kinematics climb climbing climbs ledge wall hand hands foot feet stairs stair step steps slope ground grab hold holds reach ladder",
            .doc = .{ .file = "RENDERING.md", .heading = "Animation" },
            .since = "1.1",
            .commands = &.{"limb_stats"},
        },
        .{
            .key = "poses",
            .name = "Poses you set bone by bone",
            .area = .look,
            .what = "Turn a head, an arm or a finger to where you want it, over what the character does or instead of it, and keep the pose under a name, to play like a walk or a jump.",
            .how = "Ask for the pose you want. By hand: Add component, Animation, then PosedBones, with a row for each bone.",
            .needs = &.{.agent},
            .ask = "Let the scarecrow point at the barn with its left arm.",
            .also = "pose posed posing bone bones turn turned bend finger fingers fist point pointing wave gesture stand stance head arm mannequin statue keyframe blender",
            .since = "1.1",
            .doc = .{ .file = "RENDERING.md", .heading = "Animation" },
            .commands = &.{"pose_bones"},
        },
        .{
            .key = "faces",
            .name = "Faces that smile, blink and speak",
            .area = .look,
            .what = "A character wears the blend shapes its model was made with, by name, up to 255 of them at once: a smile, a blink, a mouth that speaks.",
            .how = "Ask for the look you want. By hand: Add component, Animation, then BlendShapes, with a row for each shape.",
            .needs = &.{.agent},
            .ask = "Let the shopkeeper smile and blink when I come close.",
            .also = "face faces facial expression expressions blend shape shapes blendshape blendshapes morph target targets shape key keys smile frown blink wink eye eyes brow brows mouth lips lip sync jaw talk emotion mood arkit viseme visemes",
            .since = "1.1",
            .doc = .{ .file = "RENDERING.md", .heading = "Animation" },
            .commands = &.{"blend_shapes"},
        },
        .{
            .key = "borrowed",
            .name = "Gestures borrowed from another character",
            .area = .look,
            .what = "A walk, a wave or a dance made for one character plays on another, whatever its size and whatever its bones are called, with its feet on the ground.",
            .how = "Ask for it and name the two models. The answer says which bones found no match, and you can say which they are.",
            .needs = &.{.agent},
            .ask = "Let the robot use the walk and the run of the knight model.",
            .also = "animation retarget retargeting retargeted reuse share shared same clip clips mixamo copy transfer other model models rig rigs skeleton proportions",
            .since = "1.1",
            .doc = .{ .file = "RENDERING.md", .heading = "Animation" },
            .commands = &.{"borrow_clips"},
        },
        .{
            .key = "camera",
            .name = "A camera that follows, frames and shakes",
            .area = .look,
            .what = "It follows the player smoothly, looks ahead, stays inside the level and fades what is in the way: from the side, from above, over the shoulder or through the player's eyes.",
            .how = "Ask for the view you want. By hand: the camera's FollowCamera (Add component, Behaviour).",
            .needs = &.{.agent},
            .ask = "Put the camera behind the player, and shake it when something explodes.",
            .also = "camera follow follows first person third person view viewpoint perspective angle top down side over shoulder eyes zoom shake screen",
            .doc = .{ .file = "SCRIPTING.md", .heading = "The camera" },
            .more_docs = &.{.{ .file = "RENDERING.md", .heading = "Fading what is in the way" }},
        },

        // ── Play and test ───────────────────────────────────────────────────
        .{
            .key = "play",
            .name = "Play it while it is being made",
            .area = .play,
            .what = "The game runs beside the chat. Pause it, go one frame forward, slow it down, start from where you are looking, or keep a moment and come back to it.",
            .how = mod ++ "+P or the play button starts and pauses, " ++ mod ++ "+Shift+P stops and puts everything back. The Speed button in the tool bar has slow motion, the folder button the moments you kept (" ++ mod ++ "+Shift+S keeps one). zigame run <project> plays it in a window of its own, without the chat.",
            .opens = .{ .command = "play" },
            .ask = "Start the game at the last room, so I can try the boss.",
            .also = "play start run launch stop pause paused resume button slow slower slowly motion slowmo speed frame step rewind back moment again try change things live while running hide chat editor leave exit quit return",
            .doc = .{ .file = "EDITOR.md", .heading = "Play and test" },
            .more_docs = &.{.{ .file = "TESTING.md", .heading = "Snapshots — testing from the middle of a game" }},
            .commands = &.{
                "play",                    "pause",             "stop",              "step",                 "set_time_controls", "play_from_here",
                "restart_from_checkpoint", "list_play_changes", "keep_play_changes", "discard_play_changes", "snapshot",          "load_snapshot",
                "list_snapshots",
            },
            .sheets = &.{"snapshots"},
        },
        .{
            .key = "record",
            .name = "A video or trailer of your game",
            .area = .play,
            .what = "Record yourself playing and get a video with the game's sound (MP4 or AVI, not GIF). The recording can be drawn again later at any size, so a trailer needs no fast computer.",
            .how = "The circle in the tool bar, or " ++ mod ++ "+Shift+R, starts it and ends it; a card then opens the folder, .zigame/videos. For another size: zigame capture <project> --replay <recording> --size 1920x1080 --out trailer.mp4.",
            .needs = &.{.ffmpeg},
            .ask = "Tell me what a 30-second trailer of this game should show, shot by shot, so I can record it.",
            .also = "record recording video videos trailer teaser promo gif movie film clip capture footage gameplay screen mp4 avi youtube twitter tiktok obs stream streaming streamer live",
            .doc = .{ .file = "EDITOR.md", .heading = "Record a video" },
            .more_docs = &.{.{ .file = "RENDERING.md", .heading = "Capture" }},
        },
        .{
            .key = "pictures",
            .name = "Screenshots and photo mode",
            .area = .play,
            .what = "The game alone, without the editor around it, in a picture of up to 4K. In a terminal, zigame screenshot <project> --path-traced makes one whose light follows its true paths, which takes longer.",
            .how = "In a desktop game, zigame.photo.take() asks to save a PNG under Pictures and zigame.photo.open_folder() asks to open the folder. In the editor " ++ keys.photo ++ " is photo mode, and " ++ keys.photo_save ++ " saves a 4K picture into .zigame/captures. /screenshot saves the picture as it is into .zigame/screenshots.",
            .opens = .{ .command = "screenshot" },
            .ask = "Take three good pictures of the game for its page.",
            .also = "screenshot screenshots screen shot picture pictures photo took taken go went mode image images 4k capture store page thumbnail poster wallpaper path traced render rendered save png album",
            .doc = .{ .file = "RENDERING.md", .heading = "Capture" },
            .more_docs = &.{.{ .file = "SCRIPTING.md", .heading = "Photo mode" }},
            .commands = &.{ "screenshot", "capture" },
        },
        .{
            .key = "tests",
            .name = "The agent plays the game to check its work",
            .area = .play,
            .what = "It presses the keys, looks at the pictures and reads the numbers, and it writes play tests that you can run again whenever you like.",
            .how = "/test runs every play test of the project.",
            .opens = .{ .command = "test" },
            .ask = "Play the first level from start to end, and fix what goes wrong.",
            .also = "test tests testing tester automatic automatically by itself self unit qa bot playtest check regression",
            .doc = .{ .file = "TESTING.md", .heading = "Play tests — `tests/*.lua`" },
            .more_docs = &.{ .{ .file = "TESTING.md", .heading = "Play and look in one call" }, .{ .file = "GAME_QUALITY.md", .heading = "Let the agent check its own work" } },
            .commands = &.{ "test", "play_look", "inject_input", "probe_pixels" },
        },
        .{
            .key = "replays",
            .name = "Recordings that play back exactly",
            .area = .play,
            .what = "A recording keeps what you pressed, and plays back frame for frame: a fault you saw once can be watched again, by you or by the agent, and sent along with a report. One from an older zigame is played by that version, when it is on this computer.",
            .how = "/replays lists your recordings, each with a button to play it again.",
            .opens = .{ .command = "replays" },
            .ask = "Watch my last recording and find out why I fell through the floor.",
            .also = "replay replays play plays back again watch recording recordings recorded bug bugs report sometimes happens random reproduce repeat same deterministic older version different",
            .doc = .{ .file = "TESTING.md", .heading = "Replays — the bug-report format" },
            .more_docs = &.{.{ .file = "TESTING.md", .heading = "Who plays a recording" }},
            .commands = &.{ "replays", "replay" },
        },
        .{
            .key = "faults",
            .name = "Find out what is wrong",
            .area = .play,
            .what = "zigame reads the whole project and names the file and the line of what is wrong; the log has every error of this run; and the shapes that things collide with can be drawn over the picture.",
            .how = "Ctrl+` opens the log. /check reads the project. The bug button in the tool bar opens the list of what can be drawn; Colliders is one.",
            .opens = .{ .command = "check" },
            .ask = "Something is wrong with the door. Find out what, and fix it.",
            .also = "error errors bug bugs broken breaks crash crashes crashed log logs console output message red mean warning wrong fix debug debugging debugger collision collider hitbox hitboxes box boxes show why doesnt doesn dont don work nothing press pressing",
            .doc = .{ .file = "PROJECT_FORMAT.md", .heading = "Validation (`zigame check`)" },
            .more_docs = &.{ .{ .file = "PHYSICS.md", .heading = "Seeing it: the debug draw" }, .{ .file = "SCRIPTING.md", .heading = "The console" } },
            .commands = &.{ "check", "events", "logs", "get_state", "get_debug_draw", "set_debug_draw" },
        },
        .{
            .key = "performance",
            .name = "Why the game is slow, and what to do",
            .area = .play,
            .what = "zigame finds what costs the most, down to the line of a script, and says what helps. It also shows how long each frame takes, every slow moment of the last ten minutes, what fills the memory, and where on the picture the cost is.",
            .how = "Press F3, then Why. Beside it: Frames, 10 min, Memory and Views. What the game may take of time, memory and download, with a warning when it takes more: Settings → Performance.",
            .opens = .{ .settings = .{ .page = "performance", .row = "why_slow" } },
            .ask = "The game stutters in the forest. Find out why, and make it faster.",
            .also = "slower lag lags laggy lagging fps rate framerate stutter stutters stuttering choppy freeze freezes freezing hang hangs second performance profiler profile optimise optimize faster smooth hot bottleneck budget benchmark measure triangles polygons overdraw handle many limit ram cpu gpu",
            .doc = .{ .file = "TESTING.md", .heading = "Why is it slow?" },
            .more_docs = &.{
                .{ .file = "TESTING.md", .heading = "The last ten minutes" },
                .{ .file = "TESTING.md", .heading = "What holds the memory?" },
                .{ .file = "RENDERING.md", .heading = "Views of what a picture costs" },
            },
            .since = "1.1",
            .commands = &.{ "bench", "get_timings", "get_perf", "get_perf_settings", "set_perf_settings" },
            .settings = &.{"performance"},
        },
        .{
            .key = "resolution",
            .name = "More frames from fewer pixels",
            .area = .play,
            .what = "The scene is drawn with fewer pixels and rebuilt from the pictures before it to the screen's full size; text and buttons stay sharp. It can hold a frame rate you name by itself.",
            .how = "Settings → Rendering: a smaller size, and a frame rate to hold. A Setting on the game's options screen lets each player choose for themselves.",
            .opens = .{ .settings = .{ .page = "rendering", .row = "scene_size" } },
            .ask = "It runs at 40 frames a second. Draw it smaller, keep it sharp and hold 60.",
            .also = "resolution resolutions render scale upscale upscaler upscaling upscaled dlss fsr xess tsr temporal supersampling dynamic lower",
            .doc = .{ .file = "RENDERING.md", .heading = "Render scale" },
            .since = "1.1",
        },
        .{
            .key = "texture_memory",
            .name = "Room for large textures",
            .area = .play,
            .what = "The textures of your models and materials are loaded as large as you see them: in full close by, smaller far off, and they sharpen as you come to them. Together they get 2 GB of the graphics card's memory at most, or what you say.",
            .how = "It is on by itself; Settings → Rendering has the limit. Press F3, then Memory, to see how large each texture is, and why not larger.",
            .opens = .{ .settings = .{ .page = "rendering", .row = "texture_budget" } },
            .ask = "Which textures are the largest, and which are larger than they need to be?",
            .also = "vram 4k 8k huge stream streaming compress compressed compression mipmap mipmaps loading",
            .doc = .{ .file = "ASSETS.md", .heading = "Streamed textures" },
            .more_docs = &.{.{ .file = "ASSETS.md", .heading = "Pictures that cost more than they show" }},
            .since = "1.1",
        },

        // ── Players and network ─────────────────────────────────────────────
        .{
            .key = "controls",
            .name = "Keyboard, mouse and controllers",
            .area = .players,
            .what = "Every action of the game has its keys, mouse buttons and controller buttons. Change one and it counts at once. A controller can also rumble.",
            .how = "/input shows every action and whether a key or a button arrived; pick one to give it another key. /rumble shakes your controller once.",
            .opens = .{ .sheet = "input" },
            .ask = "Let me play with a controller too, with jump on the bottom button.",
            .also = "control controls controller controllers gamepad joystick xbox playstation dualshock key keys keyboard mouse button buttons wasd arrow rebind remap bind binding bindings change input rumble vibration vibrate vibrates shake haptics",
            .doc = .{ .file = "PROJECT_FORMAT.md", .heading = "Input map" },
            .commands = &.{ "input", "get_input_map", "set_input_map", "rumble", "controllers" },
            .sheets = &.{"input"},
            .settings = &.{"input"},
        },
        .{
            .key = "same_screen",
            .name = "Several players on one screen",
            .area = .players,
            .what = "Two or more players on one computer, sharing a keyboard or with a controller each, and a screen where each presses a button to join. They share one picture: there is no split screen.",
            .how = "Ask for it. The join screen comes up by itself in a game for two or more.",
            .needs = &.{.agent},
            .ask = "Make it a game for two on one keyboard.",
            .also = "local multiplayer couch coop co op split splitscreen screen two players player one keyboard same computer together brother sister friend party",
            .doc = .{ .file = "UI.md", .heading = "The join screen" },
            .commands = &.{ "join", "join_press" },
        },
        .{
            .key = "online",
            .name = "Online multiplayer",
            .area = .players,
            .what = if (@import("steam_settings.zig").enabled)
                "Up to 8 players, or 16 in state sync. One of you hosts on a reachable address. A trusted game can read the current Steam player's name and ID. Steam invites and relayed matches are not available yet."
            else
                "Up to 8 players in a match, or 16 if you ask the agent for it. One of you hosts it, no server needed; over the internet the host's router has to let the others in. All need the same version; who joins with another is told who has to update. No accounts, lobbies, matchmaking, leaderboards or chat.",
            .how = "Ask the agent to make the game ready for it, and try it on one computer first. In a terminal, zigame net host <project> opens a match on your computer and zigame net join <project> <address>:<port> joins it; zigame serve <project> is for a server of your own.",
            .needs = &.{.agent},
            .ask = "Make this a game for four players over the internet, and test it.",
            .also = "online multiplayer multi player network networking netcode friends friend server servers dedicated host hosting join lan party mmo massively lobby matchmaking internet play together players people many leaderboard version versions another update refused share shared scores chat voice talk microphone",
            .doc = .{ .file = "NETWORKING.md", .heading = "Playing over the network: the doors" },
            .more_docs = &.{ .{ .file = "NETWORKING.md", .heading = "A dedicated server" }, .{ .file = "NETWORKING.md", .heading = "Two versions that meet" } },
            .commands = &.{ "net_simulate", "net_status", "get_net_settings", "set_net_settings" },
            .recipes = &.{"netcode"},
            .components = &.{"Network"},
        },
        .{
            .key = "fair_match",
            .name = "Online matches that are fair",
            .area = .players,
            .what = "Each player's computer is told only what that player may know: their team, their room, what they can see. A shot counts where the player saw its target, and a skill starts at once while the host checks it.",
            .how = "Settings → Network: only what a player could see, how far they hear of things, and Fair hits. While the game runs, /who_is_told says which player knows of what, and /judged_shots how the last shots came out. In a terminal, zigame net told <project> says the first of the two.",
            .opens = .{ .settings = .{ .page = "network", .row = "told_by_sight" } },
            .needs = &.{.agent},
            .ask = "Make the match fair: nobody may know what is behind a wall.",
            .also = "cheat cheats cheater cheaters cheating wallhack hacker hackers latency ping fair unfair hidden secret",
            .since = "1.1",
            .doc = .{ .file = "NETWORKING.md", .heading = "Who is told" },
            .more_docs = &.{ .{ .file = "NETWORKING.md", .heading = "Fair hits" }, .{ .file = "NETWORKING.md", .heading = "Predicted actions" } },
            .commands = &.{ "who_is_told", "judged_shots" },
            .settings = &.{"network"},
        },
        .{
            .key = "player_controls",
            .name = "Controls a player can change",
            .area = .players,
            .what = "Whoever plays gives the game's controls other keys and buttons, on a page in the game itself. A line of text can show the button that is on the device in hand.",
            .how = "The example games have it: Esc, then Controls. In a game of your own, ask for it in the menu. /bind Jump K changes a key without the page.",
            .needs = &.{.agent},
            .ask = "Put a Controls page in the menu, and show the right button in every hint.",
            .also = "rebind remap player players own key keys button buttons control controls customize prompt prompts hint hints sensitivity invert hold toggle",
            .since = "1.1",
            .doc = .{ .file = "CONTROLS.md", .heading = "The controls page" },
            .more_docs = &.{.{ .file = "CONTROLS.md", .heading = "Button prompts" }},
            .commands = &.{ "player_settings", "bind" },
        },
        .{
            .key = "everybody",
            .name = "Subtitles, larger words, play with one hand",
            .area = .players,
            .what = "Every game has a page where a player turns on larger words, colours they can tell apart, less shaking, a slower game, play with one hand, or menus read aloud. A sound can have subtitles.",
            .how = "The example games have it: Esc, then Accessibility. In a game of your own, ask for it in the menu. /subtitles gives a sound its words, and /check_colorblind finds the colours of a picture that look alike.",
            .needs = &.{.agent},
            .ask = "Write subtitles for everything that is said, and check that nothing depends on red and green alone.",
            .also = "accessibility accessible disability disabled blind colorblind colourblind mode deaf hearing hear subtitle caption captions reader handed motion sick sickness shake flash flashing epilepsy dyslexia easier everybody small text bigger tv",
            .since = "1.1",
            .doc = .{ .file = "CONTROLS.md", .heading = "The options" },
            .more_docs = &.{ .{ .file = "AUDIO.md", .heading = "Subtitles" }, .{ .file = "CONTROLS.md", .heading = "Colours" } },
            .commands = &.{ "subtitles", "check_colorblind" },
        },

        // ── Working with the agent ──────────────────────────────────────────
        .{
            .key = "lanes",
            .name = "Several agents at once",
            .area = .agent,
            .what = "Each agent works on its own copy of the game. You watch the copies side by side, play in any of them, and take over the ones you like.",
            .how = "With Claude Code, ask for several things at the same time: each helper gets its own copy. /lane_new makes one by hand.",
            .needs = &.{ .claude_code, .git },
            .opens = .{ .command = "lane_new" },
            .ask = "Work on the level, the enemies and the music at the same time.",
            .also = "several agent agents two at once same time parallel both more multiple team",
            .doc = .{ .file = "EDITOR.md", .heading = "Several agents at once" },
            .commands = &.{ "lane_*", "merge_lane" },
            .settings = &.{"lanes"},
        },
        .{
            .key = "agent",
            .name = "Change the agent, the model and how much it thinks",
            .area = .agent,
            .what = "Claude Code, Codex or Antigravity CLI on your own account, or Gemini CLI with a paid API key. Change the agent, the model or its reasoning at any time: the conversation goes on.",
            .how = "The button under the message box names the model: click it, or press " ++ mod ++ "+Shift+M. /login signs you in again. The Stop button in the message box, or Esc there, ends a turn. Rules for every turn go into the project's AGENTS.md and .claude/CLAUDE.md, below zigame's part.",
            .needs = &.{.agent},
            .opens = .{ .settings = .{ .page = "agent" } },
            .ask = "Which model are you, and when would a bigger one do better?",
            .also = "ai model models claude codex gemini gpt opus sonnet haiku switch change choose choice sign signed in out log login logged password account think thinking hard harder effort usage limit stop stopped stuck cheap cheaper slow best better tokens instructions instruction rules always same mistake mistakes",
            .doc = .{ .file = "EDITOR.md", .heading = "Choosing the agent and model" },
            .commands = &.{ "login", "agent_model", "set_agent_model", "setup_agent" },
            .settings = &.{"agent"},
        },
        .{
            .key = "accounts",
            .name = "Sign in your way, with more than one account",
            .area = .agent,
            .what = "Sign in with your plan, your company, a code on another device, a key, a gateway, Amazon Bedrock or Google Cloud. An agent can have several accounts, yours and your work's, each with its own folder and settings, and a project remembers its own.",
            .how = "/accounts opens Settings → Coding agents: Sign in, Sign out, Set up, Add account, Change, Remove. The button under the message box (" ++ mod ++ "+Shift+M) changes this project's account. In a terminal it is zigame agent-setup accounts.",
            .needs = &.{.agent},
            .opens = .{ .settings = .{ .page = "agent" } },
            .ask = "Which of my accounts are you working on in this project?",
            .also = "work account business office second another two several accounts account login log logged in sign signed logout log out switch key keys api token gateway router proxy openrouter litellm base url bedrock aws vertex google cloud folder folders config claude_config_dir codex_home somewhere else program path environment variable variables sso company own",
            .doc = .{ .file = "EDITOR.md", .heading = "Your accounts" },
            .commands = &.{ "accounts", "logout" },
            .since = "1.1",
        },
        .{
            .key = "answers",
            .name = "Ask anything about zigame",
            .area = .agent,
            .what = "Ask in the chat how something is done, or what zigame can and cannot do. A few words after /help answer the same without the agent, and a short tour shows the editor.",
            .how = "/help and your words (/help trailer), or /tour. The documentation is on the first screen, and in every project's .zigame/docs folder.",
            .opens = .{ .command = "help" },
            .ask = "What can zigame do that would suit my game?",
            .also = "help question questions ask answer tutorial tutorials video lesson lessons course documentation docs manual guide learn teach explain",
            .doc = .{ .file = "EDITOR.md", .heading = "The chat" },
            .commands = &.{ "help", "how_to", "tour", "features" },
            .sheets = &.{"features"},
        },
        .{
            .key = "plan_first",
            .name = "See the plan before anything changes",
            .area = .agent,
            .what = "The agent plans each message you send and shows the plan on a card. Nothing changes until you press Approve.",
            .how = "Click the button under the message box (" ++ mod ++ "+Shift+M) and switch on Plan first. Only Claude Code has it.",
            .needs = &.{.claude_code},
            .ask = "Plan a boss fight for the last level.",
            .also = "plan plans before first approve see what will do outline propose",
            .doc = .{ .file = "EDITOR.md", .heading = "Choosing the agent and model" },
            .since = "1.1",
        },
        .{
            .key = "attach",
            .name = "Show the agent what you mean",
            .area = .agent,
            .what = "Give it a picture, a sound or any other file, or point at an object of the game by its name.",
            .how = "The paperclip under the message box adds a file. @ and a name points at an object, a file or a copy of the game.",
            .ask = "Make the castle look like the picture I attached.",
            .also = "picture pictures image images photo photos screenshot file files attach attachment send show upload paste drag reference sketch drawing give",
            .doc = .{ .file = "EDITOR.md", .heading = "The chat" },
        },
        .{
            .key = "commands",
            .name = "Do small things without the agent",
            .area = .agent,
            .what = "A command does one thing at once: place, undo, test, publish. It costs nothing, and the whole editor works with no agent at all.",
            .how = "Type / in the chat, or press " ++ mod ++ "+K, and pick from the list.",
            .ask = "Which / command copies what I selected?",
            .also = "slash command commands list without ai agent by hand myself small change palette type",
            .doc = .{ .file = "EDITOR.md", .heading = "The chat" },
            .commands = &.{"clear"},
        },
        .{
            .key = "permissions",
            .name = "You decide what the agent may do",
            .area = .agent,
            .what = "What needs your yes asks on a card that shows the whole request. Always allow remembers your answer on this computer, and you can take it back.",
            .how = "Settings → Permissions lists what is always allowed and what never is. Ask first or Skip prompts is behind the button under the message box (" ++ mod ++ "+Shift+M).",
            .opens = .{ .settings = .{ .page = "permissions" } },
            .ask = "What are you allowed to do here without asking me?",
            .also = "permission permissions ask asks asking every time allow always approve approval confirm confirmation yes stop delete files safe safety dangerous",
            .doc = .{ .file = "PRIVACY.md", .heading = "What you always allow" },
            .commands = &.{ "permissions", "allow_permission", "deny_permission", "remove_permission", "bypass_permissions", "reset_permissions" },
            .settings = &.{"permissions"},
        },
        .{
            .key = "turbo",
            .name = "Let it work while you are away",
            .area = .agent,
            .what = "Turbo mode answers for you by rules you write once, as long as the editor stays open. What the rules don't name is refused, and publishing, signing and spending money never pass.",
            .how = "Settings → Permissions, Turbo mode, or /turbo.",
            .opens = .{ .settings = .{ .page = "permissions", .row = "turbo" } },
            .ask = "I'm away for three hours: build the next two levels, and leave me a list of what you did.",
            .also = "sleep sleeping overnight night alone unattended keep going autonomous autonomously automatic auto itself hours away without me yolo let run open close leave window",
            .doc = .{ .file = "EDITOR.md", .heading = "Working without you" },
            .commands = &.{"turbo"},
        },
        .{
            .key = "terminal",
            .name = "From a terminal, or with another agent",
            .area = .agent,
            .what = "Almost everything the editor does is also a zigame command, and an agent of your own that speaks MCP can work on a project without the editor.",
            .how = "zigame --help lists the commands. zigame mcp <project> is the server your agent connects to.",
            .ask = "Which zigame commands would build this game from a script?",
            .also = "terminal command line cli shell console mcp server vs code vscode visual studio cursor windsurf ide another program outside script ci",
            .doc = .{ .file = "COMMANDS.md", .heading = "Projects, the editor and the agent" },
            .more_docs = &.{.{ .file = "PROJECT_FORMAT.md", .heading = "The MCP port" }},
            .commands = &.{ "agent_files", "write_agent_files" },
        },

        // ── Going back ──────────────────────────────────────────────────────
        .{
            .key = "undo",
            .name = "Undo anything, yours or the agent's",
            .area = .back,
            .what = "Every turn of the agent and every change of yours is one step, with all its files, that you can take back and put back: a deleted level, too.",
            .how = mod ++ "+Z takes the last step back and " ++ mod ++ "+Y puts it back. Undo and Redo are over the chat, too.",
            .needs = &.{.git},
            .opens = .{ .command = "undo" },
            .ask = "What did your last step change?",
            .also = "undo redo everything ai ctrl z take back revert mistake mistakes accident oops dont don like did wrong change wanted undoo deleted deletes removed lost gone",
            .doc = .{ .file = "HISTORY.md", .heading = "Undo and redo is a stack" },
            .commands = &.{ "undo", "redo" },
        },
        .{
            .key = "history",
            .name = "Every step kept, with a picture",
            .area = .back,
            .what = "A checkpoint after every change shows what the scene looked like: go back to any of them. What you leave behind is kept as well.",
            .how = "The history button over the chat, or /history: click a step to go back to it.",
            .needs = &.{.git},
            .opens = .{ .command = "history" },
            .ask = "What have we changed since this morning?",
            .also = "history version versions yesterday yesterdays last week old older earlier previous go back restore backup backups git commit commits checkpoint checkpoints timeline broke broken everything hour hours ago see changed know which start over beginning scratch",
            .doc = .{ .file = "HISTORY.md", .heading = "In the editor" },
            .more_docs = &.{.{ .file = "HISTORY.md", .heading = "Pictures" }},
            .commands = &.{ "history", "start_history", "checkpoint", "plan_rollback", "rollback", "return_to_latest", "list_aside", "restore_aside", "delete_aside", "edit_trail" },
        },
        .{
            .key = "versions",
            .name = "Try two ideas and keep the better one",
            .area = .back,
            .what = "Give a version a name, start a second line from it, change what you like there, and compare the two before you choose.",
            .how = "/versions lists them. /save_version and a name keeps the game as it is; /fork and a name starts a second line.",
            .needs = &.{.git},
            .opens = .{ .command = "versions" },
            .ask = "Keep this version as \"before the boss\", then try a darker look.",
            .also = "version versions branch branches fork variant variants try two different ideas compare comparison side by keep experiment alternative before change",
            .doc = .{ .file = "HISTORY.md", .heading = "Versions and forks" },
            .more_docs = &.{.{ .file = "HISTORY.md", .heading = "Compare" }},
            .commands = &.{ "versions", "save_version", "list_versions", "delete_version", "fork", "list_forks", "plan_switch", "switch_to", "make_main_line", "keep_both", "compare" },
        },

        // ── Sharing the game ────────────────────────────────────────────────
        .{
            .key = "publish",
            .name = "Export a game people can download",
            .area = .share,
            .what = "Your game as a program for Windows, Linux and macOS, with its icon, a version number and a list of what changed. The first build for another system downloads a part once. A Windows game gets its icon when it is built on Windows.",
            .how = "/publish: tick the systems and build. The files go into the project's dist folder; send them to a friend, or upload them. Publish from GitHub, on the same sheet, lets GitHub build for every system each time you push a version tag.",
            .opens = .{ .sheet = "publish" },
            .ask = "Build the game for Windows, and tell me which file to send my friend.",
            .also = "publish publishing export exporting build builds exe executable installer install package share friend send give play release ship distribute windows mac linux zip dmg appimage app program download standalone double click usb stick drive put github actions workflow",
            .doc = .{ .file = "PACKAGING.md", .heading = "Publishing from the editor" },
            .more_docs = &.{ .{ .file = "PACKAGING.md", .heading = "How to ship it" }, .{ .file = "PACKAGING.md", .heading = "Publish from GitHub" } },
            .commands = &.{ "publish", "get_publish_settings", "set_publish_settings", "plan_publish", "write_publish_workflow" },
            .sheets = &.{"publish"},
            .recipes = &.{"publish"},
        },
        .{
            .key = "web",
            .name = "Play it in a browser",
            .area = .share,
            // Outside: https://github.com/gpuweb/gpuweb/wiki/Implementation-Status, checked 2026-12-22
            .what = "The same game as a web page, for itch.io or a site of your own. The player's browser needs WebGPU. Chrome, Edge, Safari 26 and Firefox have it on Windows and on Macs; on Linux it depends on the graphics card. The first build for the web downloads a part once.",
            .how = "/publish and tick Web, or zigame build <project> --web.",
            .opens = .{ .sheet = "publish" },
            .ask = "Make a web version of the game and tell me how to put it online.",
            .also = "web browser browsers website site page html html5 webgl webgpu embed blog iframe link url online chrome firefox safari viewer viewers show others people",
            .doc = .{ .file = "WEB.md", .heading = "The web game" },
            .more_docs = &.{ .{ .file = "PACKAGING.md", .heading = "Web (`--web`)" }, .{ .file = "WEB.md", .heading = "Browsers" } },
        },
        .{
            .key = "itch",
            .name = "Upload to itch.io",
            .area = .share,
            .what = "Sends each build to your game's page on itch.io, from the editor.",
            .how = "Make the page on itch.io first. Then /publish: type its name, press Connect itch.io and sign in on the page that opens in your browser. On Linux and a Mac, do that once in a terminal instead, and the sheet notices: zigame publish <project> connect.",
            .needs = &.{.itch},
            .opens = .{ .command = "connect_itch" },
            .ask = "Get the game ready for itch.io, and tell me what is still missing.",
            .also = "itch io itchio upload uploading butler",
            .doc = .{ .file = "PACKAGING.md", .heading = "Uploading to itch.io" },
            .more_docs = &.{.{ .file = "PACKAGING.md", .heading = "Connect itch.io" }},
            .commands = &.{ "connect_itch", "upload_release" },
        },
        .{
            .key = "signing",
            .name = "Signed with your name",
            .area = .share,
            // What Windows and macOS do is `signing.reality`'s, with its pages.
            .what = "A game nobody signed gets a warning. On a Mac a certificate and Apple's check take it away. On Windows your name stands in it, and it goes once enough people have run the game. Windows games are signed on Windows, Mac games on a Mac.",
            .how = "Settings → Code signing picks the certificate. Without one, players choose More info, Run anyway on Windows, and Open Anyway in System Settings on a Mac. A Windows 11 PC with Smart App Control on does not run a game nobody signed.",
            .needs = &.{.certificate},
            .opens = .{ .settings = .{ .page = "signing" } },
            .ask = "What will players see when they open the game on Windows, and what can I do about it?",
            .also = "sign signed signing windows protected pc smartscreen unknown publisher mac cannot opened open gatekeeper unidentified developer damaged notarize notarization certificate certificates virus antivirus warning blocked defender",
            .doc = .{ .file = "PACKAGING.md", .heading = "What players meet, and what signing costs" },
            .commands = &.{ "get_signing", "set_signing", "test_signing" },
            .settings = &.{"signing"},
        },
        .{
            .key = "game_updates",
            .name = "Updates for people who have your game",
            .area = .share,
            .what = "The game looks for its own newer version at an address of yours, and checks that it really comes from you.",
            .how = "zigame build <project> --new-update-key, once; then --update https://… with each release, on each system you ship for. Put the files it makes at that address.",
            .needs = &.{.web_space},
            .ask = "Explain how players of this game would get its new versions by themselves.",
            .also = "update updates updating patch patches new version players people downloaded download auto fix released",
            .doc = .{ .file = "PACKAGING.md", .heading = "Updates" },
        },
        .{
            .key = "player_saves",
            .name = "Old saves that still open",
            .area = .share,
            .what = "A save from an older version of your game still opens, without what the game has no place for any more. Keep a few with the project, and zigame says what each would lose before a player finds out.",
            .how = "/keep_save and the name of a slot keeps one: do it for each version you give to players. /check_saves tries them all.",
            .ask = "Do the saves of the last version still work? Repair what they would lose.",
            .also = "savegame file files player players people progress lose lost load loading work new update compatible broken",
            .since = "1.1",
            .doc = .{ .file = "PROJECT_FORMAT.md", .heading = "Sample saves" },
            .commands = &.{ "keep_save", "check_saves" },
        },
        .{
            .key = "identity",
            .name = "The game's name, icon and window",
            .area = .share,
            .what = "Its title, its size, full screen, its version, its author and its icon.",
            .how = "Settings → Game window for the title and the size, Settings → Project details for the version, the author and the icon.",
            .opens = .{ .settings = .{ .page = "window" } },
            .ask = "Make an icon for the game and set it.",
            .also = "icon icons name rename renaming title window fullscreen full screen windowed resolution size version number logo change changing called",
            .doc = .{ .file = "PACKAGING.md", .heading = "Project identity and icons" },
            .commands = &.{ "get_window_settings", "set_window_settings", "get_metadata_settings", "set_metadata_settings" },
            .settings = &.{ "window", "metadata" },
        },

        // ── zigame itself ───────────────────────────────────────────────────
        .{
            .key = "settings",
            .name = "Every setting in one place",
            .area = .zigame,
            .what = "Yours for every project, and this project's own, with a search that knows the words people use.",
            .how = "The gear at the right end of the title bar, " ++ mod ++ "+, or /settings.",
            .opens = .{ .sheet = "settings" },
            .ask = "Where do I set how loud the music starts?",
            .also = "settings setting preferences preference options option config configure configuration find search",
            .doc = .{ .file = "EDITOR.md", .heading = "Settings" },
            .commands = &.{"settings"},
            .sheets = &.{"settings"},
        },
        .{
            .key = "appearance",
            .name = "Larger text, high contrast, less motion",
            .area = .zigame,
            .what = "The editor's text and buttons from 80 to 200 %, a high-contrast theme, solid panels, and no movement. The editor is dark; it has no light theme and no colours to choose.",
            .how = "Settings → Appearance. A change counts at once. The tips over the chat box are turned off there, too.",
            .opens = .{ .settings = .{ .page = "appearance" } },
            .ask = "How do I make the editor's text bigger?",
            .also = "tips tip hint hints offer offers theme themes dark light mode colour colours color colors text size letters font small smaller big bigger large zoom scale read eyes contrast look editor",
            .doc = .{ .file = "EDITOR.md", .heading = "Accessibility" },
            .more_docs = &.{.{ .file = "EDITOR.md", .heading = "Motion" }},
            .settings = &.{"appearance"},
        },
        .{
            .key = "shortcuts",
            .name = "Every key on one sheet",
            .area = .zigame,
            .what = "The keys of the picture, of Play, of the camera and of the chat. The whole editor works from the keyboard.",
            .how = "F1, or the question mark under the picture.",
            .opens = .{ .sheet = "shortcuts" },
            .ask = "Which keys do I need most while I build a level?",
            .also = "shortcut shortcuts hotkey hotkeys keybinding keybindings keyboard key keys combination combinations",
            .doc = .{ .file = "EDITOR.md", .heading = "The preview" },
            .sheets = &.{"shortcuts"},
        },
        .{
            .key = "updates",
            .name = "A newer zigame: updates when you want them",
            .area = .zigame,
            .what = "zigame says when a newer version is out, once you allow it to look; it can install it, and go back to the one before, unless a package manager installed it. Betas are a switch.",
            .how = "Settings → Updates, Check for updates.",
            .opens = .{ .settings = .{ .page = "updates" } },
            .ask = "Is there a newer zigame, and what does it bring?",
            .also = "update updates updating upgrade newest latest version versions beta preview early access",
            .doc = .{ .file = "EDITOR.md", .heading = "A newer zigame" },
            .more_docs = &.{.{ .file = "PACKAGING.md", .heading = "zigame updates itself" }},
            .commands = &.{ "check_engine_update", "apply_engine_update", "rollback_engine_update", "set_update_channel" },
            .settings = &.{"updates"},
        },
        .{
            .key = "upgrade",
            .name = "Old projects keep working, and move up when you say",
            .area = .zigame,
            .what = "A project stays on the zigame it was made with until you move it. The move is tried on a copy first: both versions play it when both are on this computer, and you see what differs. Undo brings the old version back.",
            .how = "In a terminal: zigame upgrade <project>. In the editor: on the card that asks, open it in the newer zigame this time, then type /upgrade.",
            .opens = .{ .sheet = "upgrade" },
            .ask = "Try this project on the newer zigame, and tell me what changes.",
            .also = "older old new version versions project game made with work works after update upgrade upgrading migrate migration compatible compatibility break breaking engine try first safe safely go back download get",
            .doc = .{ .file = "EDITOR.md", .heading = "A project on an older zigame" },
            .more_docs = &.{.{ .file = "PACKAGING.md", .heading = "Upgrading a project" }},
            .since = "1.1",
            .commands = &.{ "upgrade", "list_engines", "fetch_engine", "keep_engine" },
            .sheets = &.{"upgrade"},
            .recipes = &.{"upgrade"},
        },
        .{
            .key = "behaviour",
            .name = "After an upgrade, a game plays as it did",
            .area = .zigame,
            .what = "Where a newer zigame does something in another way, a game you move to it keeps the old way, until you turn the change on. Any other difference, in how it looks or plays, is in the report of /upgrade before you take it.",
            .how = "/get_behaviour lists the changes, with what each does now and did before. /set_behaviour and a name turns one on, and Undo turns it back.",
            .ask = "Which changes of the newer zigame does this game not use yet, and what would each one do to it?",
            .also = "behavior look looks play playing feel feels different differently changed same keep old new update upgraded since",
            .since = "1.1",
            .doc = .{ .file = "PROJECT_FORMAT.md", .heading = "Behaviour" },
            .commands = &.{ "get_behaviour", "set_behaviour" },
        },
        .{
            .key = "trust",
            .name = "Nothing runs before you trust it",
            .area = .zigame,
            .what = "A project somebody sent you can hold programs of its own. zigame lists them and asks before it runs any.",
            .how = "The card comes up the first time you open a project. Settings → Privacy lists the ones you trust, and takes one off.",
            .opens = .{ .settings = .{ .page = "privacy", .row = "trusted_projects" } },
            .ask = "What code of its own could this project run?",
            .also = "safe safely trust trusted somebody someone elses else stranger downloaded virus malware security secure hack open project",
            .doc = .{ .file = "PRIVACY.md", .heading = "Trusting a project" },
            .settings = &.{"privacy"},
        },
    };
}

test {
    _ = @import("features_tests.zig");
}
