//! **Every setting the Settings sheet has, in one table**: its name, its line
//! of help, the page it is on and the other words a person may look for it by.
//!
//! The pages draw their rows from it (`settings_rows.zig`) and the search field
//! reads it, so a setting that is on a page is one the search finds, under the
//! words the page shows (docs/EDITOR.md → "Settings").
const std = @import("std");
const ds = @import("dvui_ds");
const behaviour = @import("../project/behaviour.zig");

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
    physics,
    audio,
    input,
    snap,

    pub fn group(self: Page) Group {
        return if (@backingInt(self) < @backingInt(Page.window)) .computer else .project;
    }

    /// The page's name, in the side list and over its content.
    pub fn title(self: Page) []const u8 {
        return switch (self) {
            .appearance => "Appearance",
            .agent => "Agent",
            .permissions => "Permissions",
            .privacy => "Privacy",
            .updates => "Updates",
            .lanes => "Lanes",
            .art_tools => "Art tools",
            .signing => "Code signing",
            .window => "Game window",
            .metadata => "Project details",
            .rendering => "Rendering",
            .physics => "Physics",
            .audio => "Audio",
            .input => "Input",
            .snap => "Snapping",
        };
    }

    /// One line under the page's name: what it is for, and when it counts.
    pub fn about(self: Page) []const u8 {
        return switch (self) {
            .appearance => "How the editor looks. Changes apply at once.",
            .agent => "The coding agent in the chat.",
            .permissions => "What the agent runs here without asking you, and what it may never run, whichever CLI asks. Kept for you on this computer, never in the project.",
            .privacy => "What this computer keeps, and the projects it trusts.",
            .updates => "How zigame itself is kept up to date.",
            .lanes => "The copies kept when an agent's lane is done.",
            .art_tools => "Blender and Tripo, for making models.",
            .signing => "This computer's certificates, for every project. No password is ever stored.",
            .window => "The game's window. Applies on the next run.",
            .metadata => "What the game's launch and its package say about it.",
            .rendering => "Effects for cameras without their own, and memory for textures.",
            .physics => "Gravity and what collides with what. Apply while stopped.",
            .audio => "The mix you hear now, and the volumes the game starts with.",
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
            .physics => "settings.physics-tab",
            .audio => "settings.audio-tab",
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
            .physics => .namedIcon("settings_physics", ds.icons.atom),
            .audio => .namedIcon("settings_audio", ds.icons.volume_2),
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

    physics_mode,
    gravity,
    collision_layers,

    preview_mix,
    starting_volumes,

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
    .reduced_transparency = .{ .page = .appearance, .name = "Reduced transparency", .help = "Turns the frosted blur off. Same tint, same hairline.", .also = "glass opaque accessibility" },
    .reduced_motion = .{ .page = .appearance, .name = "Reduced motion", .help = "Sheets, menus and pages appear at once, without easing in or out.", .also = "animation accessibility" },
    .tips = .{ .page = .appearance, .name = "Tips", .help = "Now and then, a line about something zigame can do. Each comes once.", .also = "offers hints suggestions" },

    .compact_at = .{ .page = .agent, .name = "Compact the conversation at", .help = "Tokens. Earlier keeps each turn smaller and cheaper; Auto leaves it to the CLI.", .also = "context window cost claude codex" },
    .sign_in_again = .{ .page = .agent, .name = "Sign in again", .help = "For when you are signed out, or on another account.", .also = "account login log in claude codex" },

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
    .texture_budget = .{ .page = .rendering, .name = "Texture memory (MB)", .help = "Past it, a texture keeps only the detail the screen shows.", .also = "budget vram video graphics gpu megabytes" },
    .texture_streaming = .{ .page = .rendering, .name = "Stream textures", .help = "Off, every texture is whole, whatever that takes.", .also = "streaming mip levels mipmaps vram graphics memory" },

    .physics_mode = .{ .page = .physics, .name = "Mode", .also = "2d 3d jolt box2d" },
    .gravity = .{ .page = .physics, .name = "Gravity (m/s²)", .also = "fall weight" },
    .collision_layers = .{ .page = .physics, .name = "Collision layers", .also = "matrix collide groups" },

    .preview_mix = .{ .page = .audio, .name = "Preview mix", .help = "For this session only. The starting volumes say where each bus begins.", .also = "volume sound mute buses master music" },
    .starting_volumes = .{ .page = .audio, .name = "Starting volumes", .help = "1 is the file as recorded.", .also = "volume sound gain buses music" },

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
/// setting's name, help, page or other words, whatever the case. A name that
/// starts with the text comes first, then a name that holds it, then the rest,
/// each in the table's order. One that is not there with what is `open` is
/// left out.
pub fn find(text: []const u8, open: Open) Found {
    var found: Found = .{};
    const wanted = std.mem.trim(u8, text, " \t");
    if (wanted.len == 0) return found;
    for ([_]Rank{ .name_starts, .name_holds, .elsewhere }) |rank| {
        for (std.enums.values(Setting)) |setting| {
            if (found.count == max_found) return found;
            if (!open.has(setting) or rankOf(setting.info(), wanted) != rank) continue;
            found.settings[found.count] = setting;
            found.count += 1;
        }
    }
    return found;
}

const Rank = enum { name_starts, name_holds, elsewhere, not_found };

fn rankOf(info: Info, wanted: []const u8) Rank {
    var words = std.mem.tokenizeAny(u8, wanted, " \t");
    while (words.next()) |word| {
        const texts = [_][]const u8{ info.name, info.help, info.also, info.page.title(), info.page.group().title() };
        for (texts) |text| {
            if (std.ascii.findIgnoreCase(text, word) != null) break;
        } else return .not_found;
    }
    const at = std.ascii.findIgnoreCase(info.name, wanted) orelse return .elsewhere;
    return if (at == 0) .name_starts else .name_holds;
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
        // Words of two different places: the page's name and the setting's.
        .{ .text = "rendering bloom", .first = .bloom },
        .{ .text = "vram", .first = .texture_budget },
        .{ .text = "graphics memory", .first = .texture_budget },
        .{ .text = "stream", .first = .texture_streaming },
    }) |case| {
        const found = find(case.text, .project);
        errdefer std.debug.print("\"{s}\" found {d} settings\n", .{ case.text, found.count });
        try std.testing.expect(found.count > 0);
        try std.testing.expectEqual(case.first, found.settings[0]);
    }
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
