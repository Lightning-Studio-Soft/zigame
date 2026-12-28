//! **Every setting the Settings sheet has, in one table**: its name, its line
//! of help, the page it is on and the other words a person may look for it by.
//!
//! The pages draw their rows from it (`settings_rows.zig`) and the search field
//! reads it, so a setting that is on a page is one the search finds, under the
//! words the page shows (docs/EDITOR.md → "Settings").
//!
//! ## A row for a key of `project.json`
//!
//! A setting that is one key of a block with a `get_…_settings` and a
//! `set_…_settings` operation is a few lines, and none of them draws, checks or
//! writes anything (`settings_keys.zig` does):
//!
//! 1. its name in `Setting`, beside its page's others;
//! 2. its line in `table`, with the `key` it sets. The range is the model's own
//!    constants, and what the search should find it by goes in `also`:
//!
//!        .air_quality = .{ .page = .rendering, .name = "Air quality", .help = "…", .also = "fog", .key = .{
//!            .block = .rendering, .path = "air_quality", .absent = "auto", .control = .{ .choices = &.{ … } },
//!        } },
//!
//! 3. its name among the page's keys, and where the page draws its card:
//!    `_ = self.keys.row(@src(), &card, .air_quality);`
//! 4. what its tool would be told for it, in `settings_key_cases.zig`.
//!
//! A key the block does not have, a value it does not know and one of its values
//! without a button do not compile, and a row without its line in 4 fails
//! `settings_table_tests.zig`.
//!
//! **A block that has no row yet** is a name in `Block`, its model and its two
//! operations at the top of `settings_keys.zig`. **A page of its own** is a name
//! in `Page` and a file like `performance_settings_page.zig`, which is nothing but
//! such rows; `settings_sheet.zig` lists it in `drafted`, and the compiler asks for
//! the rest.
const std = @import("std");
const ds = @import("dvui_ds");
const behaviour = @import("../project/behaviour.zig");
const list_find = @import("list_find.zig");
const net = @import("../project/net_settings.zig");
const perf = @import("../project/perf_settings.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const Resolution = rendering_settings.Resolution;
const Textures = rendering_settings.Textures;

/// Whose settings a page holds: the two groups of the side list.
pub const Group = enum {
    /// This person's, on this computer, for every project.
    computer,
    /// The open project's, in its `project.json`.
    project,

    pub fn title(self: Group) []const u8 {
        return switch (self) {
            .computer => "This computer",
            .project => "This project",
        };
    }
};

/// A page of the sheet, in the side list's order.
pub const Page = enum {
    appearance,
    agent,
    permissions,
    privacy,
    updates,
    lanes,
    art_tools,
    signing,
    window,
    metadata,
    rendering,
    performance,
    physics,
    audio,
    network,
    input,
    snap,

    pub fn group(self: Page) Group {
        return if (@backingInt(self) < @backingInt(Page.window)) .computer else .project;
    }

    /// The page's name, in the side list and over its content.
    pub fn title(self: Page) []const u8 {
        return switch (self) {
            .appearance => "Appearance",
            .agent => "Coding agents",
            .permissions => "Permissions",
            .privacy => "Privacy",
            .updates => "Updates",
            .lanes => "Lanes",
            .art_tools => "Art tools",
            .signing => "Code signing",
            .window => "Game window",
            .metadata => "Project details",
            .rendering => "Rendering",
            .performance => "Performance",
            .physics => "Physics",
            .audio => "Audio",
            .network => "Network",
            .input => "Input",
            .snap => "Snapping",
        };
    }

    /// One line under the page's name: what it is for, and when it counts.
    pub fn about(self: Page) []const u8 {
        return switch (self) {
            .appearance => "How the editor looks. Changes apply at once.",
            .agent => "The coding agents on this computer, and your accounts with them. Which one a project works with is picked in its chat.",
            .permissions => "What the agent runs here without asking you, and what it may never run, whichever CLI asks. Kept for you on this computer, never in the project.",
            .privacy => "What this computer keeps, and the projects it trusts.",
            .updates => "How zigame itself is kept up to date.",
            .lanes => "The copies kept when an agent's lane is done.",
            .art_tools => "Blender and Tripo, for making models.",
            .signing => "This computer's certificates, for every project. No password is ever stored.",
            .window => "The game's window. Applies on the next run.",
            .metadata => "What the game's launch and its package say about it.",
            .rendering => "How the scene is drawn, and memory for its textures. A camera's own effects win.",
            .performance => "What the game should stay within, or you get a warning.",
            .physics => "Gravity and what collides with what. Apply while stopped.",
            .audio => "The mix you hear now, and the volumes the game starts with.",
            .network => "How an online match behaves, for everybody in it. Apply between matches.",
            .input => "What each action answers to. A change counts at once.",
            .snap => "The steps a handle snaps to while you drag it.",
        };
    }

    /// The tag of the page's entry in the side list. The names from before the
    /// list existed are kept, so what opened a page still does.
    pub fn tag(self: Page) []const u8 {
        return switch (self) {
            .appearance => "settings.appearance-tab",
            .agent => "settings.agent-tab",
            .permissions => "settings.permissions.open",
            .privacy => "settings.privacy-tab",
            .updates => "settings.updates-tab",
            .lanes => "settings.lanes-tab",
            .art_tools => "settings.tripo.open",
            .signing => "settings.signing.open",
            .window => "settings.window-tab",
            .metadata => "settings.metadata.open",
            .rendering => "settings.rendering-tab",
            .performance => "settings.performance-tab",
            .physics => "settings.physics-tab",
            .audio => "settings.audio-tab",
            .network => "settings.network-tab",
            .input => "settings.input-tab",
            .snap => "settings.snap.open",
        };
    }

    pub fn icon(self: Page) ds.Source {
        return switch (self) {
            .appearance => .namedIcon("settings_appearance", ds.icons.palette),
            .agent => .namedIcon("settings_agent", ds.icons.bot),
            .permissions => .namedIcon("settings_permissions", ds.icons.shield_check),
            .privacy => .namedIcon("settings_privacy", ds.icons.lock),
            .updates => .namedIcon("settings_updates", ds.icons.refresh_cw),
            .lanes => .namedIcon("settings_lanes", ds.icons.git_branch),
            .art_tools => .namedIcon("settings_art_tools", ds.icons.brush),
            .signing => .namedIcon("settings_signing", ds.icons.key_round),
            .window => .namedIcon("settings_window", ds.icons.app_window),
            .metadata => .namedIcon("settings_metadata", ds.icons.info),
            .rendering => .namedIcon("settings_rendering", ds.icons.sparkles),
            .performance => .namedIcon("settings_performance", ds.icons.gauge),
            .physics => .namedIcon("settings_physics", ds.icons.atom),
            .audio => .namedIcon("settings_audio", ds.icons.volume_2),
            .network => .namedIcon("settings_network", ds.icons.network),
            .input => .namedIcon("settings_input", ds.icons.gamepad_2),
            .snap => .namedIcon("settings_snap", ds.icons.magnet),
        };
    }

    /// Whether the page works before a project is open (the welcome screen):
    /// only what lives in the person's own `editor.json`.
    pub fn needsProject(self: Page) bool {
        return switch (self) {
            .appearance, .agent, .privacy, .updates => false,
            else => true,
        };
    }
};

/// One setting: a row of a page, and one answer of the search.
pub const Setting = enum {
    interface_size,
    high_contrast,
    reduced_transparency,
    reduced_motion,
    tips,

    accounts,
    compact_at,
    sign_in_again,

    always_allowed,
    always_denied,
    add_permission,
    skip_prompts,
    turbo,

    crash_reports,
    trusted_projects,

    daily_check,
    pre_releases,
    auto_install,
    check_now,

    lanes_kept,
    lanes_upload,

    blender,
    tripo,

    sign_windows,
    sign_macos,

    window_title,
    window_size,
    fullscreen,
    vsync,

    version,
    author,
    icon,
    kept_behaviour,

    scene_size,
    upscaler,
    held_frame_rate,
    picture_quality,
    quality_when,
    least_scene_size,
    most_scene_size,
    sharpness,
    air_quality,
    cloud_quality,
    weather_quality,
    effects,
    tone_mapping,
    exposure,
    bloom,
    bloom_threshold,
    vignette,
    saturation,
    contrast,
    tint,
    color_fringe,
    film_grain,
    grain_seed,
    fxaa,
    texture_budget,
    texture_streaming,

    frame_budget,
    memory_budget,
    effects_budget,
    download_budget,
    why_slow,

    physics_mode,
    gravity,
    collision_layers,

    preview_mix,
    starting_volumes,

    lockstep_rate,
    player_traffic,
    told_distance,
    told_by_sight,
    fair_hits,
    cover_time,
    look_back,

    bindings,
    controllers,

    snap_grid,
    snap_angle,
    snap_scale,

    pub fn info(self: Setting) Info {
        return table.get(self);
    }
};

/// What a setting is called and where it is.
pub const Info = struct {
    page: Page,
    name: []const u8,
    /// One line of help under the name; empty where the name says it all.
    help: []const u8 = "",
    /// Other words a person looks for it by; never shown.
    also: []const u8 = "",
    /// The key of `project.json` it sets, when it is that and nothing more.
    key: ?Key = null,
};

/// **The one key of `project.json` a row sets** (`settings_keys.zig`).
pub const Key = struct {
    block: Block,
    /// Its name in the block, through the objects on the way: "resolution.scale".
    path: []const u8,
    control: Control,
    /// What the row shows of a file without the key, when that is not the value
    /// the model gives it. Choosing it takes the key out of the file.
    absent: ?[]const u8 = null,
    /// The file has a share of 1, and the row says and takes hundredths: 0.67 is 67.
    percent: bool = false,
};

/// A block of `project.json` that has a `get_…_settings` and a `set_…_settings`
/// operation, by its name in the file.
pub const Block = enum { rendering, perf, net };

/// What sets a key.
pub const Control = union(enum) {
    /// A switch, for a key that is true or false.
    toggle,
    /// A few values side by side. One the file has and this list does not is
    /// one more of them.
    choices: []const Choice,
    /// A number to type.
    number: Number,
    /// An optional variable name.
    variable,
};

pub const Choice = struct {
    /// As the file has it, or in hundredths (`Key.percent`).
    value: []const u8,
    label: []const u8,
};

pub const Number = struct {
    /// The least and the most it may be, as the file has it.
    least: f64,
    most: f64,
    /// What an empty field says, for a key that may be left out: "No limit".
    empty: []const u8 = "",
};

const update_words = @import("update_notice.zig");

/// Every change a game may keep the old way of, by both its names.
const kept_words = blk: {
    var words: []const u8 = "behaviour behavior compatibility upgrade version before";
    for (behaviour.table) |change| words = words ++ " " ++ change.name ++ " " ++ change.title;
    break :blk words;
};

const table: std.EnumArray(Setting, Info) = .init(.{
    .interface_size = .{ .page = .appearance, .name = "Interface size", .help = "Type and controls together, from 80 to 200\u{a0}%.", .also = "scale zoom dpi font text bigger smaller" },
    .high_contrast = .{ .page = .appearance, .name = "High contrast", .help = "Every label and focus ring at WCAG AA.", .also = "theme accessibility colors colours" },
    .reduced_transparency = .{ .page = .appearance, .name = "Reduced transparency", .help = "Turns the frosted blur off. Same tint, same hairline.", .also = "glass blur opaque accessibility" },
    .reduced_motion = .{ .page = .appearance, .name = "Reduced motion", .help = "Sheets, menus and pages appear at once, without easing in or out.", .also = "animation accessibility" },
    .tips = .{ .page = .appearance, .name = "Tips", .help = "Now and then, a line about something zigame can do. Each comes once.", .also = "offers hints suggestions" },

    .accounts = .{ .page = .agent, .name = "Accounts and sign-in", .also = "claude codex antigravity google gemini agent work account second login log in logout log out sign out api key token gateway router proxy bedrock vertex config folder program path environment variables claude_config_dir codex_home launch arguments models" },
    .compact_at = .{ .page = .agent, .name = "Compact the conversation at", .help = "Tokens, for Claude Code and Codex. Earlier keeps each turn smaller and cheaper; Auto leaves it to the CLI.", .also = "context window cost claude codex" },
    .sign_in_again = .{ .page = .agent, .name = "Sign in again", .help = "The agent in this project's chat, in the chat: for when it says you are signed out.", .also = "account login log in claude codex gemini antigravity google" },

    .always_allowed = .{ .page = .permissions, .name = "Always allowed", .also = "tools approve ask" },
    .always_denied = .{ .page = .permissions, .name = "Always denied", .also = "tools refuse block" },
    .add_permission = .{ .page = .permissions, .name = "Add a tool", .also = "allow deny" },
    .skip_prompts = .{ .page = .permissions, .name = "Skip every permission prompt", .also = "bypass dangerous approve all" },
    .turbo = .{ .page = .permissions, .name = "Turbo mode", .also = "policy unattended away" },

    .crash_reports = .{ .page = .privacy, .name = "Write a crash report if the editor crashes", .help = "Stays on this computer. No project paths or content; nothing is uploaded.", .also = "log diagnostics telemetry" },
    .trusted_projects = .{ .page = .privacy, .name = "Trusted projects", .help = "Remove one and the card asks again the next time it opens.", .also = "folders trust" },

    .daily_check = .{ .page = .updates, .name = update_words.daily_label, .help = update_words.daily_caption, .also = "update upgrade network" },
    .pre_releases = .{ .page = .updates, .name = update_words.channel_label, .help = update_words.channel_caption, .also = "update channel rc prerelease" },
    .auto_install = .{ .page = .updates, .name = update_words.auto_label, .help = update_words.auto_caption, .also = "upgrade download" },
    .check_now = .{ .page = .updates, .name = "Check for updates", .also = "upgrade version release notes" },

    .lanes_kept = .{ .page = .lanes, .name = "Lane copies kept", .also = "agents branches history" },
    .lanes_upload = .{ .page = .lanes, .name = "Upload each to the project's git remote", .also = "push backup" },

    .blender = .{ .page = .art_tools, .name = "Blender", .help = "Find or install Blender, for the models the agent makes. Its card opens in the chat.", .also = "3d models mesh setup" },
    .tripo = .{ .page = .art_tools, .name = "Tripo account", .also = "key models 3d api" },

    .sign_windows = .{ .page = .signing, .name = "Windows", .also = "certificate pfx thumbprint smartscreen timestamp sign" },
    .sign_macos = .{ .page = .signing, .name = "macOS", .also = "certificate identity notary apple developer sign mac" },

    .window_title = .{ .page = .window, .name = "Title", .help = "Empty uses the project's name.", .also = "name caption" },
    .window_size = .{ .page = .window, .name = "Size", .help = "In pixels.", .also = "resolution width height" },
    .fullscreen = .{ .page = .window, .name = "Fullscreen", .also = "full screen" },
    .vsync = .{ .page = .window, .name = "VSync", .help = "Draws in step with the display, so nothing tears.", .also = "vertical sync frame rate fps tearing" },

    .version = .{ .page = .metadata, .name = "Version", .also = "release number" },
    .author = .{ .page = .metadata, .name = "Author", .also = "studio company publisher" },
    .icon = .{ .page = .metadata, .name = "Icon", .help = "A square PNG in the project.", .also = "picture image" },
    .kept_behaviour = .{ .page = .metadata, .name = "Kept from an older zigame", .help = "What stays as it was before the game was upgraded, until you turn it on.", .also = kept_words },

    .scene_size = .{ .page = .rendering, .name = "Size the scene is drawn at", .help = "Against the window's own. Smaller is faster: at 50\u{a0}% the graphics card draws a quarter of the pixels. Text and menus stay sharp.", .also = "resolution render scale upscale upscaling dlss fsr xess pixels fps faster slow blurry", .key = .{
        .block = .rendering,
        .path = "resolution.scale",
        .percent = true,
        .control = .{ .choices = &.{
            .{ .value = "100", .label = "100\u{a0}%" },
            .{ .value = "80", .label = "80\u{a0}%" },
            .{ .value = "67", .label = "67\u{a0}%" },
            .{ .value = "50", .label = "50\u{a0}%" },
        } },
    } },
    // Left out, nothing is chosen: a file with none of these keys draws at the
    // window's size, where "Over time" is a choice of its own.
    .upscaler = .{ .page = .rendering, .name = "How a smaller scene fills the window", .help = "Over time brings back detail from the frames before and smooths edges, at 100\u{a0}% too. Frame by frame only enlarges, as a browser build always does.", .also = "upscale upscaler upscaling dlss fsr xess tsr taa temporal spatial resolution anti-aliasing blurry", .key = .{
        .block = .rendering,
        .path = "resolution.upscaler",
        .absent = "",
        .control = .{ .choices = &.{
            .{ .value = "temporal", .label = "Over time" },
            .{ .value = "spatial", .label = "Frame by frame" },
        } },
    } },
    .held_frame_rate = .{ .page = .rendering, .name = "Frame rate to hold", .help = "The game's own window draws the scene smaller when the graphics card is late, and larger again when it has time. This preview and a browser build keep the size above.", .also = "fps dynamic resolution smooth stutter 60", .key = .{
        .block = .rendering,
        .path = "resolution.frame_rate",
        .control = .{ .choices = &.{
            .{ .value = "0", .label = "Off" },
            .{ .value = "30", .label = "30" },
            .{ .value = "60", .label = "60" },
            .{ .value = "120", .label = "120" },
        } },
    } },
    .picture_quality = .{ .page = .rendering, .name = "Picture quality", .help = "Project keeps the scene's settings. With a frame rate to hold, Auto times the picture and adjusts shadows and fur. The other choices fix the detail.", .also = "dynamic performance shadows fur", .key = .{
        .block = .rendering,
        .path = "resolution.quality",
        .control = .{ .choices = &.{
            .{ .value = "project", .label = "Project" },
            .{ .value = "auto", .label = "Auto" },
            .{ .value = "standard", .label = "Standard" },
            .{ .value = "balanced", .label = "Balanced" },
            .{ .value = "low", .label = "Low" },
            .{ .value = "minimum", .label = "Minimum" },
        } },
    } },
    .quality_when = .{ .page = .rendering, .name = "When Auto may adjust", .help = "Name a game variable. While it is off or missing, Auto holds the detail and size. Leave blank to allow changes at any time.", .also = "variable title menu quality", .key = .{
        .block = .rendering,
        .path = "resolution.quality_when",
        .control = .variable,
    } },
    .least_scene_size = .{ .page = .rendering, .name = "Smallest size a player may choose (%)", .help = "On the game's own options screen. Holding a frame rate goes no lower either, unless the size above is lower.", .also = "resolution render scale minimum least", .key = .{
        .block = .rendering,
        .path = "resolution.min_scale",
        .percent = true,
        .control = .{ .number = .{ .least = Resolution.least_scale, .most = Resolution.most_scale } },
    } },
    .most_scene_size = .{ .page = .rendering, .name = "Largest size a player may choose (%)", .help = "Holding a frame rate goes no higher either, unless the size above is higher. Over 100\u{a0}% each pixel is the average of several, which is smoother and slower.", .also = "resolution render scale maximum most supersampling", .key = .{
        .block = .rendering,
        .path = "resolution.max_scale",
        .percent = true,
        .control = .{ .number = .{ .least = Resolution.least_scale, .most = Resolution.most_scale } },
    } },
    .sharpness = .{ .page = .rendering, .name = "Sharpness (%)", .help = "How much of what Over time softens is made crisp again. 0 leaves it soft.", .also = "sharpen blurry crisp upscale resolution", .key = .{
        .block = .rendering,
        .path = "resolution.sharpness",
        .percent = true,
        .control = .{ .number = .{ .least = 0, .most = 1 } },
    } },
    .air_quality = .{ .page = .rendering, .name = "Air quality", .help = "For scenes with Air on in their Environment: light shafts, mist and haze. Finer costs more; Auto goes by the graphics card.", .also = "fog volumetric god rays beams", .key = .{
        .block = .rendering,
        .path = "air_quality",
        .absent = "auto",
        .control = .{ .choices = &.{
            .{ .value = "auto", .label = "Auto" },
            .{ .value = "low", .label = "Low" },
            .{ .value = "medium", .label = "Medium" },
            .{ .value = "high", .label = "High" },
        } },
    } },
    .cloud_quality = .{ .page = .rendering, .name = "Cloud quality", .help = "For scenes with Clouds. Finer costs more; Auto goes by the graphics card.", .also = "sky overcast weather", .key = .{
        .block = .rendering,
        .path = "cloud_quality",
        .absent = "auto",
        .control = .{ .choices = &.{
            .{ .value = "auto", .label = "Auto" },
            .{ .value = "low", .label = "Low" },
            .{ .value = "medium", .label = "Medium" },
            .{ .value = "high", .label = "High" },
        } },
    } },
    .weather_quality = .{ .page = .rendering, .name = "Rain and snow quality", .help = "How many drops and flakes fall. Only High has puddles; Auto goes by the graphics card.", .also = "weather storm sand puddle", .key = .{
        .block = .rendering,
        .path = "weather_quality",
        .absent = "auto",
        .control = .{ .choices = &.{
            .{ .value = "auto", .label = "Auto" },
            .{ .value = "low", .label = "Low" },
            .{ .value = "medium", .label = "Medium" },
            .{ .value = "high", .label = "High" },
        } },
    } },
    .effects = .{ .page = .rendering, .name = "Enable effects", .also = "post processing" },
    .tone_mapping = .{ .page = .rendering, .name = "Tone mapping", .also = "aces reinhard hdr" },
    .exposure = .{ .page = .rendering, .name = "Exposure (EV)", .also = "brightness" },
    .bloom = .{ .page = .rendering, .name = "Bloom", .also = "glow" },
    .bloom_threshold = .{ .page = .rendering, .name = "Bloom threshold", .also = "glow" },
    .vignette = .{ .page = .rendering, .name = "Vignette", .also = "dark corners edges" },
    .saturation = .{ .page = .rendering, .name = "Saturation", .also = "color colour" },
    .contrast = .{ .page = .rendering, .name = "Contrast" },
    .tint = .{ .page = .rendering, .name = "Tint red, green, blue", .also = "color colour grading" },
    .color_fringe = .{ .page = .rendering, .name = "Color fringe", .also = "chromatic aberration colour" },
    .film_grain = .{ .page = .rendering, .name = "Film grain", .also = "noise" },
    .grain_seed = .{ .page = .rendering, .name = "Grain seed", .also = "noise" },
    .fxaa = .{ .page = .rendering, .name = "Anti-aliasing", .also = "fxaa jagged edges smoothing" },
    .texture_budget = .{ .page = .rendering, .name = "Texture memory (MB)", .help = "Past it, a texture keeps only the detail the screen shows.", .also = "budget vram video graphics gpu megabytes", .key = .{
        .block = .rendering,
        .path = "textures.budget_mb",
        .control = .{ .number = .{ .least = 1, .most = Textures.most_mb } },
    } },
    .texture_streaming = .{ .page = .rendering, .name = "Stream textures", .help = "Off, every texture is whole, whatever that takes.", .also = "streaming mip levels mipmaps vram graphics memory", .key = .{
        .block = .rendering,
        .path = "textures.streaming",
        .control = .toggle,
    } },

    .frame_budget = .{ .page = .performance, .name = "How long a picture may take (ms)", .help = "A game that stays over it gets a warning in the chat, and a red line in the panel F3 opens.", .also = "budget frame time frame rate fps milliseconds slow lag 60 30", .key = .{
        .block = .perf,
        .path = "budget_ms",
        .control = .{ .number = .{ .least = perf.min_budget_ms, .most = perf.max_budget_ms } },
    } },
    .memory_budget = .{ .page = .performance, .name = "Memory the game may hold (MB)", .help = "Its pictures, models, sounds and scripts together. Over it the chat names what holds the most.", .also = "budget limit ram vram textures", .key = .{
        .block = .perf,
        .path = "memory_budget_mb",
        .control = .{ .number = .{ .least = perf.min_memory_budget_mb, .most = perf.max_memory_budget_mb, .empty = "No limit" } },
    } },
    .effects_budget = .{ .page = .performance, .name = "What effects may take (ms)", .help = "Of the graphics card's time for one picture. Over it, fires and explosions are drawn with fewer particles.", .also = "budget limit smoke fire vfx gpu", .key = .{
        .block = .perf,
        .path = "effects_ms",
        .control = .{ .number = .{ .least = 0, .most = perf.max_budget_ms, .empty = "A quarter" } },
    } },
    .download_budget = .{ .page = .performance, .name = "What the download may weigh (MB)", .help = "The game's own files in a build. Over it every build and check names the largest.", .also = "budget limit file size package publish", .key = .{
        .block = .perf,
        .path = "download_budget_mb",
        .control = .{ .number = .{ .least = perf.min_download_budget_mb, .most = perf.max_download_budget_mb, .empty = "No limit" } },
    } },
    .why_slow = .{ .page = .performance, .name = "Why is it slow?", .help = "What costs the most in the running game, down to the line of a script, and what helps. F3 opens it too.", .also = "performance profiler lag stutter fps frame rate bottleneck" },

    .physics_mode = .{ .page = .physics, .name = "Mode", .also = "2d 3d jolt box2d" },
    .gravity = .{ .page = .physics, .name = "Gravity (m/s²)", .also = "fall weight" },
    .collision_layers = .{ .page = .physics, .name = "Collision layers", .also = "matrix collide groups" },

    .preview_mix = .{ .page = .audio, .name = "Preview mix", .help = "For this session only. The starting volumes say where each bus begins.", .also = "volume sound mute buses master music" },
    .starting_volumes = .{ .page = .audio, .name = "Starting volumes", .help = "1 is the file as recorded.", .also = "volume sound gain buses music" },

    .lockstep_rate = .{ .page = .network, .name = "Input sent a second", .help = "In a lockstep match. Less often is less to send, and a press counts a little later.", .also = "tick rate hz online multiplayer bandwidth latency", .key = .{
        .block = .net,
        .path = "tick_rate",
        .control = .{ .choices = &.{
            .{ .value = "60", .label = "60" },
            .{ .value = "30", .label = "30" },
            .{ .value = "20", .label = "20" },
            .{ .value = "15", .label = "15" },
        } },
    } },
    .player_traffic = .{ .page = .network, .name = "Most sent to a player (bytes a second)", .help = "In a state-sync match. With more to tell, what matters most goes first.", .also = "online multiplayer bandwidth traffic data upload budget", .key = .{
        .block = .net,
        .path = "bytes_per_second",
        .control = .{ .number = .{ .least = net.min_bytes_per_second, .most = net.max_bytes_per_second } },
    } },
    .told_distance = .{ .page = .network, .name = "How far a player hears of things (m)", .help = "In a state-sync match. What is farther away is not sent to them; 0 is everything.", .also = "online multiplayer relevance distance radius range", .key = .{
        .block = .net,
        .path = "relevance",
        .control = .{ .number = .{ .least = 0, .most = net.max_relevance } },
    } },
    .told_by_sight = .{ .page = .network, .name = "Only what a player could see", .help = "In a state-sync match. What a wall hides is not sent, so no cheat can show it.", .also = "online multiplayer line of sight wallhack cheater hidden", .key = .{
        .block = .net,
        .path = "sight",
        .control = .toggle,
    } },
    .fair_hits = .{ .page = .network, .name = "Fair hits", .help = "In a state-sync match. A player's shots and blades meet everybody where that player saw them.", .also = "online multiplayer lag compensation latency rewind shoot", .key = .{
        .block = .net,
        .path = "fair_hits",
        .control = .toggle,
    } },
    .cover_time = .{ .page = .network, .name = "Safe behind cover after (ms)", .help = "With fair hits: hidden this long, a player is no longer hit where they were.", .also = "online multiplayer lag wall corner", .key = .{
        .block = .net,
        .path = "cover_ms",
        .control = .{ .number = .{ .least = 0, .most = net.max_look_back_ms } },
    } },
    .look_back = .{ .page = .network, .name = "Farthest look back (ms)", .help = "How old what a player saw may be when their blow is judged. Auto is 500, and 700 with fair hits.", .also = "online multiplayer lag compensation rewind ping", .key = .{
        .block = .net,
        .path = "rewind_max_ms",
        .control = .{ .number = .{ .least = 0, .most = net.max_look_back_ms, .empty = "Auto" } },
    } },

    .bindings = .{ .page = .input, .name = "Actions and keys", .also = "bindings rebind controls keyboard mouse" },
    .controllers = .{ .page = .input, .name = "Controllers", .also = "gamepad joystick rumble" },

    .snap_grid = .{ .page = .snap, .name = "Grid (m)", .also = "move step gizmo" },
    .snap_angle = .{ .page = .snap, .name = "Angle (°)", .also = "rotate step gizmo degrees" },
    .snap_scale = .{ .page = .snap, .name = "Scale step", .also = "resize gizmo" },
});

/// Most answers a search shows; more would not be an answer.
pub const max_found: usize = 24;

/// What a search found, best first.
pub const Found = struct {
    settings: [max_found]Setting = undefined,
    count: usize = 0,

    pub fn slice(self: *const Found) []const Setting {
        return self.settings[0..self.count];
    }
};

/// What is open: it decides which settings there are.
pub const Open = enum {
    nothing,
    project,
    /// A project that keeps something of an older zigame's
    /// (`kept_settings_group.zig`).
    older_project,

    fn has(self: Open, setting: Setting) bool {
        return switch (self) {
            .nothing => !setting.info().page.needsProject(),
            .project => setting != .kept_behaviour,
            .older_project => true,
        };
    }
};

/// **The settings `text` finds**: every word of it is somewhere in the
/// setting's name, help or page, or begins one of its other words, as in every list
/// (`list_find.zig`). A name that starts with the text comes first, then a name that
/// holds it, then what is called so, then what only mentions it, each in the table's
/// order. One that is not there with what is `open` is left out.
pub fn find(text: []const u8, open: Open) Found {
    var found: Found = .{};
    const wanted = std.mem.trim(u8, text, " \t");
    if (wanted.len == 0) return found;
    for (list_find.found_ranks) |rank| {
        for (std.enums.values(Setting)) |setting| {
            if (found.count == max_found) return found;
            if (!open.has(setting) or rankOf(setting.info(), wanted) != rank) continue;
            found.settings[found.count] = setting;
            found.count += 1;
        }
    }
    return found;
}

fn rankOf(info: Info, wanted: []const u8) list_find.Rank {
    return list_find.rankOf(wanted, .{
        .name = info.name,
        .group = info.page.group().title(),
        .about = info.help,
        .also = info.also,
        .place = info.page.title(),
    });
}

test "every page has a setting the search finds, and its own tag" {
    for (std.enums.values(Page), 0..) |page, index| {
        var settings: usize = 0;
        for (std.enums.values(Setting)) |setting| {
            if (setting.info().page == page) settings += 1;
        }
        try std.testing.expect(settings > 0);
        for (std.enums.values(Page)[0..index]) |other| try std.testing.expect(!std.mem.eql(u8, page.tag(), other.tag()));
    }
}

test "a search finds a setting by its name, its help and the words people use for it, best first" {
    const Case = struct { text: []const u8, first: Setting };
    for ([_]Case{
        .{ .text = "Interface size", .first = .interface_size },
        .{ .text = "zoom", .first = .interface_size },
        .{ .text = "BLUR", .first = .reduced_transparency },
        .{ .text = "resolution", .first = .window_size },
        .{ .text = "volume", .first = .starting_volumes },
        .{ .text = "contrast", .first = .contrast },
        .{ .text = "high con", .first = .high_contrast },
        .{ .text = "rebind", .first = .bindings },
        .{ .text = "tokens", .first = .compact_at },
        .{ .text = " grid ", .first = .snap_grid },
        .{ .text = "antigravity", .first = .accounts },
        .{ .text = "log out", .first = .accounts },
        .{ .text = "gateway", .first = .accounts },
        // Words of two different places: the page's name and the setting's.
        .{ .text = "rendering bloom", .first = .bloom },
        .{ .text = "sharp", .first = .sharpness },
        .{ .text = "frame rate", .first = .held_frame_rate },
        .{ .text = "fog quality", .first = .air_quality },
        .{ .text = "memory", .first = .memory_budget },
        .{ .text = "download size", .first = .download_budget },
        .{ .text = "why slow", .first = .why_slow },
        .{ .text = "vram", .first = .texture_budget },
        .{ .text = "graphics memory", .first = .texture_budget },
        .{ .text = "stream", .first = .texture_streaming },
        .{ .text = "cloud", .first = .cloud_quality },
        .{ .text = "rain", .first = .weather_quality },
        .{ .text = "cheat", .first = .told_by_sight },
        .{ .text = "lag compensation", .first = .fair_hits },
        .{ .text = "traffic", .first = .player_traffic },
        .{ .text = "aliasing", .first = .fxaa },
        .{ .text = "gravity", .first = .gravity },
        .{ .text = "tick rate", .first = .lockstep_rate },
    }) |case| {
        const found = find(case.text, .project);
        errdefer std.debug.print("\"{s}\" found {d} settings\n", .{ case.text, found.count });
        try std.testing.expect(found.count > 0);
        try std.testing.expectEqual(case.first, found.settings[0]);
    }
}

test "a search finds what decides how fast a game is, by the words people have for it" {
    const Case = struct { text: []const u8, among: []const Setting };
    var missing: usize = 0;
    for ([_]Case{
        // The window's size is one too.
        .{ .text = "resolution", .among = &.{ .window_size, .scene_size, .upscaler, .held_frame_rate, .least_scene_size, .most_scene_size } },
        .{ .text = "upscale", .among = &.{ .scene_size, .upscaler, .sharpness } },
        .{ .text = "DLSS", .among = &.{ .scene_size, .upscaler } },
        .{ .text = "fps", .among = &.{ .scene_size, .held_frame_rate, .vsync, .frame_budget, .why_slow } },
        .{ .text = "frame rate", .among = &.{ .held_frame_rate, .vsync, .frame_budget } },
        .{ .text = "budget", .among = &.{ .frame_budget, .memory_budget, .effects_budget, .download_budget } },
        .{ .text = "slow", .among = &.{ .scene_size, .frame_budget, .why_slow } },
    }) |case| {
        const found = find(case.text, .project);
        for (case.among) |setting| {
            if (std.mem.indexOfScalar(Setting, found.slice(), setting) != null) continue;
            std.debug.print("\"{s}\" does not find {t}\n", .{ case.text, setting });
            missing += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), missing);
}

test "a search finds nothing for no words and for words no setting has, and before a project only the person's own settings" {
    try std.testing.expectEqual(@as(usize, 0), find("", .project).count);
    try std.testing.expectEqual(@as(usize, 0), find("   ", .project).count);
    try std.testing.expectEqual(@as(usize, 0), find("quaternion soup", .project).count);
    try std.testing.expect(find("gravity", .project).count > 0);
    try std.testing.expectEqual(@as(usize, 0), find("gravity", .nothing).count);
    try std.testing.expect(find("contrast", .nothing).count > 0);
}

test "a search finds what a game keeps from an older zigame, by each change's name, in a project that has it" {
    for (behaviour.table) |change| {
        for ([_][]const u8{ change.name, change.title }) |text| {
            errdefer std.debug.print("\"{s}\" is not found\n", .{text});
            try std.testing.expectEqual(Setting.kept_behaviour, find(text, .older_project).settings[0]);
            for (find(text, .project).slice()) |setting| try std.testing.expect(setting != .kept_behaviour);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), find("behaviour", .nothing).count);
}
