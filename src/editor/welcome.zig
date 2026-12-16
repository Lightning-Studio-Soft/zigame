//! The welcome sheet: what the window shows
//! before a project is open. Double-clicking `zigame.exe` lands here, as does
//! `zigame editor <dir>` on a folder that is not a project.
//!
//! It fills the window (the two panes only exist once a project is open) and
//! offers the three ways in:
//!
//! 1. **Recent projects** — from `recent.zig`; a folder that no longer exists is
//!    greyed with "not found" and says so when clicked.
//! 2. **New project** — name, location (default `~/zigame`, created on demand)
//!    and a template picker built from `project/templates.zig`, so a template
//!    added there appears here with no change. A card is the pretty name, the
//!    template's one-line description and its `controls` line ("Controls: WASD
//!    …", left out when the template binds nothing), so the gallery reads on
//!    its own. Create runs the same code path as `zigame new` (template + `git
//!    init` + first commit) and opens the result.
//! 3. **Open a folder** — a path field (`~` expanded), plus a native folder
//!    picker when the SDL binding has one.
//! 4. **Examples** — the finished example games (`templates.examples`), each
//!    with **Open a copy**: a fresh project in the Location field's folder,
//!    numbered when the name is taken, never the embedded original
//!    (`openExample`, docs/TEMPLATES.md → "Examples").
//!
//! Everything that decides something lives in a plain method — `openPath`,
//! `createProject`, `folderName`, `prettyTemplateName` — so `welcome_tests.zig`
//! drives the whole state machine with no window. `draw` only renders and calls
//! those; the frame loop (`game.zig`) polls `takeOpened()` at the end of a frame
//! and starts the project runtime.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const sdl3 = @import("sdl3");
const project_mod = @import("../project/project.zig");
const manifest_mod = @import("../project/manifest.zig");
const templates = @import("../project/templates.zig");
const recent = @import("recent.zig");
const trusted_projects = @import("trusted_projects.zig");
const user_paths = @import("user_paths.zig");
const title_bar = @import("title_bar.zig");
const host_look = @import("host_look.zig");
const layout = @import("layout.zig");
const keyboard_focus = @import("keyboard_focus.zig");
const ui_dump = @import("ui_dump.zig");
const Context = @import("context.zig").Context;

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.welcome);

/// Whether the SDL binding in use exposes the native folder picker
/// (`SDL_ShowOpenFolderDialog`). Without it the path field is the only way.
pub const has_folder_dialog = @hasDecl(sdl3, "dialog") and @hasDecl(sdl3.dialog, "showOpenFolder");

/// Widest the sheet's content column gets, in logical pixels. 900 held the
/// cards' wrapped text above the fold of a first-time 1400x860 window at an
/// 11 px body; at 13 px the same column ended Create at 970
/// (`type_scale_tests.zig`), so it widened to let each card wrap less.
const page_max_width: f32 = 1040;
/// The new-project form's share of the two-column layout. Not a half: the form
/// carries the template gallery, and a card is one of `templates.all.len` equal
/// slices of whatever the form gets.
const form_share: f32 = 0.62;
/// Below this the two columns stack. A 1280x720 window at 175 % DPI is only
/// ~730 logical pixels wide, so this has to be well under that or the common
/// case never gets the side-by-side layout.
const two_column_min_width: f32 = 620;
/// Longest project name / path a field takes.
const name_capacity = 96;
const path_capacity = 512;
/// How many numbered copies of one example "Open a copy" tries before it
/// says every name is taken.
const max_copies: usize = 99;

/// Each example card's "Open a copy" button, by tag (a test presses them).
pub const example_tags = [_][]const u8{ "welcome-example-0", "welcome-example-1", "welcome-example-2", "welcome-example-3", "welcome-example-4", "welcome-example-5" };

comptime {
    // One tag per example: a fifth example needs a fifth tag here.
    if (templates.examples.len > example_tags.len) @compileError("add a tag to welcome.example_tags");
}

/// Each template card, by tag (a test walks to them with Tab).
pub const template_tags = [_][]const u8{ "welcome-template-0", "welcome-template-1", "welcome-template-2", "welcome-template-3", "welcome-template-4", "welcome-template-5", "welcome-template-6", "welcome-template-7" };

comptime {
    // One tag per template: a ninth template needs a ninth tag here.
    if (templates.all.len > template_tags.len) @compileError("add a tag to welcome.template_tags");
}

/// What the sheet is telling the user right now.
pub const Status = struct {
    text: []const u8,
    is_error: bool,
    /// Where it is said. A form's refusal is said beside what it is about:
    /// the banner at the top of the sheet is scrolled out of view whenever
    /// Create is (the clean-account live gate, 2026-09-27).
    place: Place = .top,
};

/// **Where a status is drawn** — next to the thing it is about, so it is on
/// screen when the button that raised it is. `.top` is the banner under the
/// header (a project that would not open, from the frame loop).
pub const Place = enum {
    top,
    /// Under the Name field (an empty name: the field gets the keyboard).
    name,
    /// Under the Location field.
    location,
    /// Under Create (anything else Create refused).
    create,
    /// Under the recent list (a remembered folder that is gone).
    recent,
    /// Under Open (the folder field refused).
    open,
    /// Under the example cards (Open a copy refused).
    examples,
};

pub const Options = struct {
    /// A note under the header, e.g. why `zigame editor <dir>` did not open.
    notice: ?[]const u8 = null,
    /// Prefills the "Open a folder" field.
    open_path: ?[]const u8 = null,
    /// How `Create` makes the project; tests turn git off.
    create: project_mod.CreateOptions = .{},
    /// Where the recent-project list is read from. Null is this user's real
    /// one; a path that does not exist is an empty list.
    ///
    /// ⚠ The headless pane dump (`ui_dump.WelcomeScene`) names a file that
    /// cannot exist, and `location` a fixed string, because **a measurement of
    /// this sheet must not depend on the machine taking it**: the real defaults
    /// are this user's recent projects and this user's home directory, so a
    /// committed fixture would be a picture of one developer's desktop.
    recent_file: ?[]const u8 = null,
    /// Prefills the "Location" field. Null is `user_paths.projectsDir`.
    location: ?[]const u8 = null,
};

pub const Welcome = struct {
    allocator: Allocator,
    io: std.Io,
    /// Owns `notice`, `status.text` and `opened`.
    arena: std.heap.ArenaAllocator,
    /// The remembered projects, newest first (loaded once, at init).
    recent: recent.List,
    /// Per entry: its folder is gone.
    missing: [recent.max_entries]bool = @splat(false),
    /// Wall-clock seconds at init, for the "3 hours ago" captions.
    now: i64,

    name_buffer: [name_capacity]u8 = @splat(0),
    location_buffer: [path_capacity]u8 = @splat(0),
    open_buffer: [path_capacity]u8 = @splat(0),
    /// Index into `templates.all`.
    template: usize = 0,

    notice: ?[]const u8 = null,
    status: ?Status = null,
    /// Set by `openPath` / `createProject`; the frame loop takes it.
    opened: ?[]const u8 = null,
    create_options: project_mod.CreateOptions,
    /// A native folder dialog is open (its answer arrives on another thread).
    browsing: bool = false,
    /// A status arrived and has not been scrolled into view yet: the frame
    /// that first draws it brings it on screen (`drawStatusAt`).
    status_unseen: bool = false,
    /// The Name field takes the keyboard on the next frame (dvui scrolls a
    /// focused widget into view): when the sheet opens, so a newcomer types
    /// the game's name at once (the first-hour walk, 2026-12-05), and when
    /// Create refused the name.
    focus_name: bool = true,

    /// Build the sheet: load the recent list, mark the folders that are gone and
    /// fill the location field with the default projects folder.
    pub fn init(allocator: Allocator, io: std.Io, options: Options) Welcome {
        var sheet: Welcome = .{
            .allocator = allocator,
            .io = io,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .recent = if (options.recent_file) |file| recent.loadFile(allocator, io, file) else recent.load(allocator, io),
            .now = recent.nowSeconds(io),
            .create_options = options.create,
        };
        for (sheet.recent.items(), 0..) |entry, index| {
            if (index >= sheet.missing.len) break;
            sheet.missing[index] = !isDirectory(io, entry.path);
        }
        if (options.notice) |text| sheet.notice = sheet.own(text);
        if (options.open_path) |text| setBuffer(&sheet.open_buffer, text);
        // The default template is the one a new user wants to see move.
        if (templates.find("sandbox3d")) |_| {
            for (templates.all, 0..) |template, index| {
                if (std.mem.eql(u8, template.name, "sandbox3d")) sheet.template = index;
            }
        }
        if (options.location) |fixed| {
            setBuffer(&sheet.location_buffer, fixed);
        } else if (user_paths.projectsDir(allocator)) |location| {
            defer allocator.free(location);
            setBuffer(&sheet.location_buffer, location);
        }
        return sheet;
    }

    pub fn deinit(self: *Welcome) void {
        self.recent.deinit();
        self.arena.deinit();
    }

    /// The project the user chose, if any. The path stays valid until `deinit`.
    pub fn takeOpened(self: *Welcome) ?[]const u8 {
        const path = self.opened orelse return null;
        self.opened = null;
        return path;
    }

    // ─── The state machine (no dvui below this line) ─────────────────────────

    /// The typed project name, trimmed.
    pub fn nameText(self: *const Welcome) []const u8 {
        return trimmed(&self.name_buffer);
    }

    /// The typed location, trimmed.
    pub fn locationText(self: *const Welcome) []const u8 {
        return trimmed(&self.location_buffer);
    }

    /// The typed folder to open, trimmed.
    pub fn openText(self: *const Welcome) []const u8 {
        return trimmed(&self.open_buffer);
    }

    /// The selected template.
    pub fn templateName(self: *const Welcome) []const u8 {
        if (self.template >= templates.all.len) return templates.all[0].name;
        return templates.all[self.template].name;
    }

    /// Select the template at `index` (ignored when out of range).
    pub fn selectTemplate(self: *Welcome, index: usize) void {
        if (index < templates.all.len) self.template = index;
    }

    /// Where `Create` would put the project: `<location>/<folder name>`,
    /// absolute, `~` expanded. Caller frees. Null when either half is missing.
    pub fn plannedPath(self: *Welcome, allocator: Allocator) ?[]u8 {
        const name = self.nameText();
        if (name.len == 0) return null;
        var folder_buffer: [name_capacity]u8 = undefined;
        const folder = folderName(&folder_buffer, name);
        if (folder.len == 0) return null;
        const location = self.expand(self.locationText()) orelse return null;
        return std.fs.path.join(allocator, &.{ location, folder }) catch null;
    }

    /// Open the folder at `raw` (`~` expanded, trimmed). Sets `opened` on
    /// success, otherwise a status explaining what is wrong.
    pub fn openPath(self: *Welcome, raw: []const u8) void {
        const text = std.mem.trim(u8, raw, " \t\r\n\"");
        if (text.len == 0) {
            self.failAt(.open, "Type the folder of a zigame project, or pick one above.", .{});
            return;
        }
        const path = self.expand(text) orelse {
            self.failAt(.open, "That path could not be resolved.", .{});
            return;
        };
        if (!isDirectory(self.io, path)) {
            self.failAt(.open, "No such folder: {s}", .{path});
            return;
        }
        if (!isProject(self.allocator, self.io, path)) {
            self.failAt(.open, "{s} is not a zigame project (no {s}). Create one on the left.", .{ path, manifest_mod.file_name });
            return;
        }
        self.opened = path;
    }

    /// Create the project the form describes (template + `git init` + first
    /// commit, the `zigame new` path) and open it.
    pub fn createProject(self: *Welcome) void {
        const name = self.nameText();
        if (name.len == 0) {
            self.failAt(.name, "Give your game a name first.", .{});
            self.focus_name = true;
            return;
        }
        if (self.locationText().len == 0) {
            self.failAt(.location, "Choose a folder to create the project in.", .{});
            return;
        }
        const dir = self.plannedPath(self.arena.allocator()) orelse {
            self.failAt(.name, "That name and location do not make a usable folder.", .{});
            self.focus_name = true;
            return;
        };
        var project = project_mod.Project.createWithOptions(
            self.allocator,
            dir,
            self.templateName(),
            name,
            self.create_options,
        ) catch |err| {
            switch (err) {
                error.AlreadyExists => self.failAt(.create, "{s} already holds a project — open it instead.", .{dir}),
                error.InvalidProjectName => {
                    self.failAt(.name, "Give your game a name first.", .{});
                    self.focus_name = true;
                },
                error.UnknownTemplate => self.failAt(.create, "That template is not available.", .{}),
                error.AccessDenied => self.failAt(.create, "No permission to write in {s}.", .{dir}),
                else => self.failAt(.create, "Could not create {s}: {s}", .{ dir, @errorName(err) }),
            }
            return;
        };
        defer project.deinit();
        log.info("created \"{s}\" from template {s} at {s}", .{ name, self.templateName(), project.root });
        // The person just made it: its files are the engine's own, so no
        // trust card (docs/PRIVACY.md -> "Trusting a project").
        trusted_projects.trustNewProject(self.allocator, self.io, project.root);
        self.opened = self.own(project.root);
        self.status = null;
    }

    /// Open the recent entry at `index` (a missing folder says so).
    pub fn openRecent(self: *Welcome, index: usize) void {
        const items = self.recent.items();
        if (index >= items.len) return;
        self.openPath(items[index].path);
        // Said under the list the row is in, not under the folder field.
        if (self.status) |*status| {
            if (status.is_error) status.place = .recent;
        }
    }

    /// **Open an example as a COPY** (docs/TEMPLATES.md → "Examples"): a fresh
    /// project from `templates.examples[index]` — files, manifest, `git init`
    /// and a first commit, the `zigame new --example` path — inside the
    /// Location field's folder, which is the folder the person picked. It is
    /// named after the example ("Mushroom Forest"), or "Mushroom Forest 2", 3,
    /// … when that folder is taken: nothing already on disk is ever written
    /// into, and the example itself cannot be, because it is bytes in the
    /// binary.
    pub fn openExample(self: *Welcome, index: usize) void {
        if (index >= templates.examples.len) return;
        const example = templates.examples[index];
        if (self.locationText().len == 0) {
            self.failAt(.examples, "Choose the folder to copy the example into: the Location field above.", .{});
            return;
        }
        const location = self.expand(self.locationText()) orelse {
            self.failAt(.examples, "That location could not be resolved.", .{});
            return;
        };
        var pretty_buffer: [64]u8 = undefined;
        const pretty = prettyTemplateName(&pretty_buffer, example.name);
        const copy = self.freeCopy(location, pretty) orelse {
            self.failAt(.examples, "Every copy name of {s} in {s} is taken.", .{ pretty, location });
            return;
        };
        var project = project_mod.Project.createWithOptions(
            self.allocator,
            copy.path,
            example.name,
            copy.name,
            self.create_options,
        ) catch |err| {
            switch (err) {
                error.AccessDenied => self.failAt(.examples, "No permission to write in {s}.", .{location}),
                else => self.failAt(.examples, "Could not copy {s} into {s}: {s}", .{ pretty, copy.path, @errorName(err) }),
            }
            return;
        };
        defer project.deinit();
        log.info("copied the example {s} to {s}", .{ example.name, project.root });
        trusted_projects.trustNewProject(self.allocator, self.io, project.root);
        self.opened = self.own(project.root);
        self.status = null;
    }

    /// Where a copy goes, and what it is called.
    const Copy = struct {
        name: []const u8,
        path: []const u8,
    };

    /// The first `<location>/<Name>`, `<Name 2>`, … that does not exist at
    /// all. Owned by the sheet's arena.
    fn freeCopy(self: *Welcome, location: []const u8, pretty: []const u8) ?Copy {
        const arena = self.arena.allocator();
        var attempt: usize = 1;
        while (attempt <= max_copies) : (attempt += 1) {
            const name = if (attempt == 1)
                arena.dupe(u8, pretty) catch return null
            else
                std.fmt.allocPrint(arena, "{s} {d}", .{ pretty, attempt }) catch return null;
            var folder_buffer: [name_capacity]u8 = undefined;
            const folder = folderName(&folder_buffer, name);
            const path = std.fs.path.join(arena, &.{ location, folder }) catch return null;
            if (pathExists(self.io, path)) continue;
            return .{ .name = name, .path = path };
        }
        return null;
    }

    /// Report a failure to the user (and to the log), in the banner at the top
    /// of the sheet. The frame loop uses it when starting a chosen project
    /// fails; the form's own refusals are said beside the form (`failAt`).
    pub fn fail(self: *Welcome, comptime format: []const u8, args: anytype) void {
        self.failAt(.top, format, args);
    }

    /// Report a failure **where it belongs** (`Place`). The frame that first
    /// draws it scrolls it into view, so the words are on screen whichever
    /// button or key raised them.
    pub fn failAt(self: *Welcome, place: Place, comptime format: []const u8, args: anytype) void {
        const text = std.fmt.allocPrint(self.arena.allocator(), format, args) catch "Something went wrong.";
        log.warn(format, args);
        self.status = .{ .text = text, .is_error = true, .place = place };
        self.status_unseen = true;
    }

    /// `~` / `~/x` expanded to the user's home; anything else copied. Owned by
    /// the sheet's arena.
    fn expand(self: *Welcome, path: []const u8) ?[]const u8 {
        const arena = self.arena.allocator();
        if (path.len > 0 and path[0] == '~' and (path.len == 1 or path[1] == '/' or path[1] == '\\')) {
            const home = user_paths.homeDir(self.allocator) orelse return arena.dupe(u8, path) catch null;
            defer self.allocator.free(home);
            const rest = std.mem.trimStart(u8, path[1..], "/\\");
            if (rest.len == 0) return arena.dupe(u8, home) catch null;
            return std.fs.path.join(arena, &.{ home, rest }) catch null;
        }
        return arena.dupe(u8, path) catch null;
    }

    fn own(self: *Welcome, text: []const u8) []const u8 {
        return self.arena.allocator().dupe(u8, text) catch "";
    }

    // ─── Drawing ─────────────────────────────────────────────────────────────

    /// The whole window: the native chrome, the title bar, then the sheet.
    pub fn draw(self: *Welcome, ctx: *Context) void {
        // The welcome sheet is a top-level screen too, so it declares its own
        // drag region: without this the window could not be moved until a
        // project was open.
        title_bar.installChrome(ctx.window);
        self.drawSheet(ctx, true);
    }

    /// The sheet itself, so it can be measured with no OS window behind it.
    ///
    /// `chrome` draws the title bar. `installChrome` dereferences
    /// `ctx.window` on the spot, and a headless harness has none — which is
    /// exactly why `ui_dump.Scene` leaves the title bar out of every other
    /// pane too (docs/TESTING.md → "The UI dump and lint"). `zigame ui
    /// dump|lint|shots --pane welcome` passes false and measures everything
    /// below the bar.
    pub fn drawSheet(self: *Welcome, ctx: *Context, chrome: bool) void {
        const theme = ds.tokens.current;
        // Runs after `root.deinit` (defers unwind in reverse): the keyboard's
        // focus ring over everything the sheet drew (`keyboard_focus.drawRing`).
        defer keyboard_focus.drawRing();
        // On Linux, with the chrome, it is the window's own root, framed as
        // the shell's is (`title_bar.windowRoot`), so its corners are the
        // window's; Windows and macOS round the window themselves.
        var root = if (chrome and host_look.system == .linux) title_bar.windowRoot(@src(), ctx.window.isFocused(), title_bar.edgeOf(ctx.window)) else dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = theme.surface_0 },
        });
        defer root.deinit();
        if (chrome) title_bar.draw(ctx, "Welcome", &.{});

        const outer_padding = layout.snap(theme.space_xl);

        var scroll = ds.scrollArea(@src()).expand(.both).draw();
        {
            // ⚠ **The column is CENTRED BY A SNAPPED MARGIN, not by gravity.**
            // dvui's `gravity_x = 0.5` puts half the leftover width on the left,
            // and half of an odd remainder is half a logical pixel — 0.875 of a
            // physical one at 175 %. Every edge inside the column inherits it,
            // which was eleven `snapped` findings from one number: both cards,
            // all three fields, both buttons and every template card
            // (`zigame ui lint . --pane welcome --scale 1.75`, 2026-09-06).
            // Rounding the margin UP and giving the column what is left keeps
            // the left edge exact and the column at most a pixel narrower.
            const available = scroll.sa.data().contentRect().w;
            const wanted = @min(page_max_width + 2 * outer_padding, @max(320, available));
            const side_margin = layout.snapUp(@max(0, (available - wanted) / 2));
            const column_width = @max(0, available - 2 * side_margin - 2 * outer_padding);
            var page = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_lg }, .{
                .min_size_content = .{ .w = column_width, .h = 0 },
                .max_size_content = .{ .w = column_width, .h = dvui.max_float_safe },
                .padding = dvui.Rect.all(outer_padding),
                .margin = .{ .x = side_margin, .w = side_margin },
            });
            defer page.deinit();

            self.drawHeader();
            if (self.notice) |text| _ = drawBanner(text, false);
            self.drawStatusAt(.top);

            if (column_width >= two_column_min_width) {
                // Both halves are pinned to the same width: left to itself, a
                // horizontal box hands the widest child the leftover space and
                // the new-project form is much wider than the two side cards.
                // **The form takes the larger share**, because the template
                // gallery lives in it and a card is one of N equal slices of
                // that share: at an even split the four cards were 73 logical
                // px each and every description broke mid-word. The two side
                // cards hold a heading, a sentence and a field, and read fine
                // in what is left.
                //
                // Snapped: the RIGHT column starts at `form_width + space_md`,
                // so a fractional split puts its card, its field and both its
                // buttons on a three-quarter pixel at 175 %.
                const usable = column_width - theme.space_md;
                const form_width = layout.snapDown(usable * form_share);
                const side_width = @max(0, usable - form_width);
                var columns = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_md }, .{ .expand = .horizontal });
                defer columns.deinit();
                {
                    var left = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_md }, columnOpts(form_width, 0));
                    defer left.deinit();
                    self.drawNewProject();
                }
                {
                    // The examples go under the two short cards, where a
                    // first-time window has room for them above the fold —
                    // under New project they were off the bottom of a 1400 x
                    // 860 window (the fixture that found it, 2026-09-26).
                    var right = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_md }, columnOpts(side_width, 1));
                    defer right.deinit();
                    self.drawRecent();
                    self.drawOpenFolder(ctx);
                    self.drawExamples();
                }
            } else {
                self.drawNewProject();
                self.drawExamples();
                self.drawRecent();
                self.drawOpenFolder(ctx);
            }
        }
        scroll.deinit();
        self.pollBrowse();
    }

    /// The status, if it belongs at `place`: a banner, and — on the first
    /// frame it is drawn — scrolled into view (the sheet is one scroll area,
    /// and dvui's `scrollTo` brings a rect inside the nearest one).
    fn drawStatusAt(self: *Welcome, place: Place) void {
        const status = self.status orelse return;
        if (status.place != place) return;
        const shown = drawBanner(status.text, status.is_error);
        if (self.status_unseen) {
            self.status_unseen = false;
            dvui.scrollTo(.{ .screen_rect = shown });
        }
    }

    fn drawHeader(self: *Welcome) void {
        _ = self;
        const theme = ds.tokens.current;
        var header = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer header.deinit();
        {
            // ⚠ **The wordmark row states its own height, and the dot is centred
            // by a SNAPPED MARGIN.** The row used to be as tall as whatever a
            // 24 px heading measured (43.20 logical = 75.60 physical at 175 %),
            // and `gravity_y = 0.5` on a 21-physical dot split a 54.6 px
            // remainder in half — so the dot sat on a fraction, and the whole
            // sheet under the header inherited the row's fractional height.
            // Stating the height and rounding the inset DOWN puts both on the
            // grid and leaves the spare physical pixel underneath, where nothing
            // follows it (`title_bar.zig` centres its pills the same way).
            const wordmark_font = ds.fontSemibold(theme.font_size_2xl);
            const row_height = layout.snap(wordmark_font.textHeight());
            var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .min_size_content = .{ .w = 0, .h = row_height },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = row_height },
            });
            defer row.deinit();
            const dot_size = layout.snap(12);
            var dot = dvui.box(@src(), .{}, .{
                .min_size_content = .{ .w = dot_size, .h = dot_size },
                .margin = .{ .y = layout.snapDown(@max(0, (row_height - dot_size) / 2)) },
                .background = true,
                .color_fill = .{ .color = theme.accent },
                .corners = dvui.CornerRect.round(dot_size / 2),
            });
            dot.deinit();
            dvui.labelNoFmt(@src(), "zigame", .{}, .{
                .font = wordmark_font,
                .color_text = .{ .color = theme.text_primary },
                // No padding: the row's height IS the line box, so the label
                // fills it and adds no remainder of its own.
                .padding = dvui.Rect.all(0),
                .gravity_y = 0.5,
            });
        }
        wrapped(@src(), 0, "An AI-first game engine: describe your game in the chat and watch it appear.", ds.font(theme.font_size_md), theme.text_secondary);
    }

    fn drawNewProject(self: *Welcome) void {
        const theme = ds.tokens.current;
        var card = ds.card(@src()).variant(.filled).gap(theme.space_sm).padding(theme.space_md).expand(.horizontal).draw();
        defer card.deinit();
        sectionTitle(0, "New project");

        fieldLabel(0, "Name");
        const name = textField(@src(), 1, &self.name_buffer, "My Game");
        if (self.focus_name) {
            // The field the refusal is about takes the keyboard; dvui scrolls
            // a focused widget into view on the next frame.
            self.focus_name = false;
            dvui.focusWidget(name.id, null, null);
        }
        self.drawStatusAt(.name);
        fieldLabel(1, "Location");
        const location = textField(@src(), 2, &self.location_buffer, "~");
        self.drawStatusAt(.location);
        {
            // The folder the two fields above add up to — and a line there
            // from the start, so the first letter of a name does not add one
            // and push every template card down under the pointer (25 px
            // at 1.0, the first-hour walk, 2026-12-05). Before a name it says
            // where the folder will go, in the Location's own words.
            var hint_buffer: [path_capacity + 64]u8 = undefined;
            const planned = self.plannedPath(self.allocator);
            defer if (planned) |path| self.allocator.free(path);
            const location_text = self.locationText();
            const hint = if (planned) |path|
                std.fmt.bufPrint(&hint_buffer, "Creates {s}", .{path}) catch path
            else if (location_text.len > 0)
                std.fmt.bufPrint(&hint_buffer, "Creates a new folder in {s}", .{location_text}) catch "Creates a new folder there."
            else
                "Pick a location for the new folder.";
            wrapped(@src(), 0, hint, ds.font(theme.font_size_md), theme.text_muted);
        }

        fieldLabel(2, "Template");
        {
            // **The gallery is as many ROWS as it needs.** Every card is an
            // equal share of its row, so a row of four in the 420 logical px the
            // form gets on a 1280 px window at 175 % is 85 px a card — and every
            // description breaks inside words ("a spinning cu / be",
            // "PlayerControll / er"). No layout rule can see that: the text is
            // not clipped, it wraps, and it wraps badly. `templatesPerRow` is
            // the floor that decides how many fit; found by the live drive
            // (2026-09-06), pinned by `welcome_tests.zig`.
            var gallery = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{ .expand = .horizontal });
            defer gallery.deinit();
            const per_row = templatesPerRow(gallery.data().contentRect().w, templates.all.len);
            var first: usize = 0;
            while (first < templates.all.len) {
                const last = @min(first + per_row, templates.all.len);
                var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                    .id_extra = first,
                    .expand = .horizontal,
                });
                // Every row's cards are the width of a FULL row's share, so a
                // short last row leaves its slack at the end instead of drawing
                // two fat cards under four thin ones.
                const card_width = templateCardWidth(row.data().contentRect().w, per_row);
                for (templates.all[first..last], first..) |template, index| {
                    if (self.drawTemplateCard(template, index, card_width)) self.selectTemplate(index);
                }
                row.deinit();
                first = last;
            }
        }

        {
            var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
            defer row.deinit();
            if (ds.button(@src(), "Create").variant(.filled).icon("plus", ds.icons.plus).iconFirst().draw()) {
                self.createProject();
            }
            dvui.labelNoFmt(@src(), "git init and a first commit are made for you.", .{}, .{
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme.text_muted },
                .gravity_y = 0.5,
            });
        }
        self.drawStatusAt(.create);
        if (name.enter_pressed or location.enter_pressed) self.createProject();
    }

    /// One selectable template card. Returns true when clicked.
    fn drawTemplateCard(self: *Welcome, template: templates.Template, index: usize, width: f32) bool {
        const theme = ds.tokens.current;
        const selected = index == self.template;
        var frame = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
            .id_extra = index,
            .tag = template_tags[index],
            .expand = .vertical,
            .min_size_content = .{ .w = width, .h = 0 },
            .max_size_content = .{ .w = width, .h = dvui.max_float_safe },
            .background = true,
            // A selected template is a tonal surface with a SOLID accent ring:
            // the accent at an alpha over a near-black card is the navy the
            // design system ruled out (dvui-ds `d800c43`).
            .color_fill = .{ .color = if (selected) theme.accentSoft() else theme.surface_2 },
            .color_border = .{ .color = if (selected) theme.accent else theme.border },
            // ⚠ `ds.border`, not `Rect.all`: a 1 logical px border is 1.75
            // physical, so a card 26 logical px wider than its content is a
            // HALF physical pixel wider than a whole number — and the next
            // card in the row starts on it.
            .border = ds.border(theme.border_width),
            .corners = dvui.CornerRect.round(theme.radius_md),
            .padding = ds.paddingXY(theme.space_md, theme.space_md),
        });
        // A tab stop, so the keyboard reaches every card: Enter or Space picks
        // it (`dvui.clicked` answers the activate key) and the editor's ring
        // shows where the keyboard is (the first-hour walk, 2026-12-05: Tab went
        // Name, Location, Create, and every game came from the first template).
        dvui.tabIndexSet(frame.data().id, null, frame.data().borderRectScale().r);
        const clicked = dvui.clicked(frame.data(), .{});
        var title_buffer: [64]u8 = undefined;
        // ⚠ **Wrapped, like the description under it.** A card is one of N equal
        // shares of the row, so its width shrinks every time a template is
        // added — and a one-line title in a fixed-width card is a title that
        // gets cut off. "Top Down 2D" wanted 82 logical px in a 73 px card at
        // four templates, which is `ui_lint.elided` reporting it by name
        // (2026-09-06).
        wrapped(
            @src(),
            index,
            prettyTemplateName(&title_buffer, template.name),
            ds.fontMedium(theme.font_size_md),
            if (selected) theme.text_primary else theme.text_secondary,
        );
        // On the SELECTED card's tonal fill the neutral ladder fails (the
        // description 4.10:1, the controls line 2.19:1 — `contrast_tests.zig`'s
        // highlight rule): the fill's own ink instead.
        wrapped(@src(), index, template.description, ds.font(theme.font_size_sm), if (selected) theme.accentOnSoft() else theme.text_secondary);
        // The keys, on their own quieter line, so the gallery answers "what do
        // I press?" without opening anything. A template that binds nothing
        // (`empty`) leaves `controls` empty and gets no line at all.
        if (template.controls.len > 0) {
            var controls_buffer: [192]u8 = undefined;
            const line = std.fmt.bufPrint(&controls_buffer, "Controls: {s}", .{template.controls}) catch template.controls;
            wrapped(@src(), index, line, ds.font(theme.font_size_sm), if (selected) theme.accentOnSoft() else theme.text_muted);
        }
        frame.deinit();
        return clicked;
    }

    /// **The Examples card**: one card per finished example game, each with
    /// **Open a copy** (`openExample`). Laid out like the template gallery —
    /// as many rows as keep every card above `min_card_content_width`.
    fn drawExamples(self: *Welcome) void {
        const theme = ds.tokens.current;
        var card = ds.card(@src()).variant(.filled).gap(theme.space_sm).padding(theme.space_md).expand(.horizontal).draw();
        defer card.deinit();
        sectionTitle(3, "Examples");
        wrapped(@src(), 0, "Finished small games to open, play and take apart. Open a copy puts a fresh one in the Location folder above; the example itself never changes.", ds.font(theme.font_size_md), theme.text_muted);
        var gallery = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer gallery.deinit();
        const count = templates.examples.len;
        const per_row = templatesPerRow(gallery.data().contentRect().w, count);
        var first: usize = 0;
        while (first < count) {
            const last = @min(first + per_row, count);
            var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .id_extra = first,
                .expand = .horizontal,
            });
            const card_width = templateCardWidth(row.data().contentRect().w, per_row);
            for (templates.examples[first..last], first..) |example, index| {
                if (drawExampleCard(example, index, card_width)) self.openExample(index);
            }
            row.deinit();
            first = last;
        }
        self.drawStatusAt(.examples);
    }

    /// One example: its name, what it is, what it grew from, and **Open a
    /// copy**. Returns true when that button was pressed.
    fn drawExampleCard(example: templates.Template, index: usize, width: f32) bool {
        const theme = ds.tokens.current;
        var frame = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
            .id_extra = index,
            .expand = .vertical,
            .min_size_content = .{ .w = width, .h = 0 },
            .max_size_content = .{ .w = width, .h = dvui.max_float_safe },
            .background = true,
            .color_fill = .{ .color = theme.surface_2 },
            .color_border = .{ .color = theme.border },
            .border = ds.border(theme.border_width),
            .corners = dvui.CornerRect.round(theme.radius_md),
            .padding = ds.paddingXY(theme.space_md, theme.space_md),
        });
        defer frame.deinit();
        var title_buffer: [64]u8 = undefined;
        wrapped(@src(), index, prettyTemplateName(&title_buffer, example.name), ds.fontMedium(theme.font_size_md), theme.text_primary);
        wrapped(@src(), index, example.description, ds.font(theme.font_size_sm), theme.text_secondary);
        var base_buffer: [64]u8 = undefined;
        var grown_buffer: [96]u8 = undefined;
        const grown = std.fmt.bufPrint(&grown_buffer, "Grown from {s}", .{prettyTemplateName(&base_buffer, example.based_on)}) catch example.based_on;
        wrapped(@src(), index, grown, ds.font(theme.font_size_sm), theme.text_muted);
        return ds.button(@src(), "Open a copy")
            .variant(.outlined)
            .size(.sm)
            .icon("copy", ds.icons.copy)
            .iconFirst()
            .idExtra(index)
            .tag(example_tags[index])
            .draw();
    }

    fn drawRecent(self: *Welcome) void {
        const theme = ds.tokens.current;
        var card = ds.card(@src()).variant(.filled).gap(theme.space_sm).padding(theme.space_md).expand(.horizontal).draw();
        defer card.deinit();
        sectionTitle(1, "Recent projects");
        const items = self.recent.items();
        if (items.len == 0) {
            wrapped(@src(), 0, "Nothing here yet. The games you create or open are listed here.", ds.font(theme.font_size_md), theme.text_muted);
            return;
        }
        for (items, 0..) |entry, index| {
            const gone = index < self.missing.len and self.missing[index];
            if (self.drawRecentRow(entry, index, gone)) self.openRecent(index);
        }
        self.drawStatusAt(.recent);
    }

    /// One recent row: name, path, and either its age or "not found".
    fn drawRecentRow(self: *Welcome, entry: recent.Entry, index: usize, gone: bool) bool {
        const theme = ds.tokens.current;
        var hovered = false;
        var row = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
            .id_extra = index,
            .expand = .horizontal,
            .background = true,
            .color_fill = .{ .color = if (hoveredLast(index)) theme.surface_3 else theme.surface_2 },
            .corners = dvui.CornerRect.round(theme.radius_md),
            .padding = ds.paddingXY(theme.space_md, theme.space_sm),
        });
        const clicked = dvui.clicked(row.data(), .{ .hovered = &hovered });
        const name_color = if (gone) theme.text_muted else if (hovered) theme.accent else theme.text_primary;
        {
            // Name and age share the first line (a spacer pushes the age right);
            // the path gets the second, clipped when it is too long. Putting the
            // age beside a full-width column instead would leave it no room: the
            // path's natural width eats the whole row.
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .id_extra = index, .expand = .horizontal });
            defer line.deinit();
            dvui.labelNoFmt(@src(), if (entry.name.len > 0) entry.name else std.fs.path.basename(entry.path), .{}, .{
                .font = ds.fontMedium(theme.font_size_md),
                .color_text = .{ .color = name_color },
                .gravity_y = 0.5,
                .id_extra = index,
            });
            ds.spacer(@src());
            var age_buffer: [48]u8 = undefined;
            const caption: []const u8 = if (gone) "not found" else recent.describeAge(&age_buffer, entry.opened_at, self.now);
            dvui.labelNoFmt(@src(), caption, .{}, .{
                .font = ds.font(theme.font_size_md),
                // The quieter red is a TOKEN, not the loud one at an alpha: a
                // colour at 0.8 over a near-black surface is a different hue,
                // not the same colour turned down (dvui-ds `d800c43`).
                .color_text = .{ .color = if (gone) theme.destructive_muted else theme.text_ghost },
                .gravity_y = 0.5,
                .id_extra = index,
            });
        }
        dvui.labelNoFmt(@src(), entry.path, .{}, .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = if (gone) theme.text_ghost else theme.text_muted },
            .id_extra = index,
        });
        row.deinit();
        const key: dvui.Id = @fromBackingInt(@intCast(0x3000 + index));
        dvui.dataGetPtrDefault(null, key, "_zg_hover", bool, false).* = hovered;
        return clicked;
    }

    /// Whether row `index` was hovered on the previous frame (the fill is painted
    /// before this frame's hover is known).
    fn hoveredLast(index: usize) bool {
        const key: dvui.Id = @fromBackingInt(@intCast(0x3000 + index));
        return dvui.dataGetPtrDefault(null, key, "_zg_hover", bool, false).*;
    }

    fn drawOpenFolder(self: *Welcome, ctx: *Context) void {
        const theme = ds.tokens.current;
        var card = ds.card(@src()).variant(.filled).gap(theme.space_sm).padding(theme.space_md).expand(.horizontal).draw();
        defer card.deinit();
        sectionTitle(2, "Open a folder");
        wrapped(@src(), 0, "Any folder holding a project.json.", ds.font(theme.font_size_md), theme.text_muted);
        const field = textField(@src(), 3, &self.open_buffer, host_look.examplePath());
        {
            var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
            defer row.deinit();
            if (ds.button(@src(), "Open").variant(.outlined).icon("folder-open", ds.icons.folder_open).iconFirst().draw()) {
                self.openPath(self.openText());
            }
            if (has_folder_dialog) {
                if (ds.button(@src(), "Browse…").variant(.ghost).disabled(self.browsing).draw()) self.browse(ctx);
            }
        }
        self.drawStatusAt(.open);
        if (field.enter_pressed) self.openPath(self.openText());
    }

    // ─── The native folder picker ────────────────────────────────────────────

    /// SDL answers on its own thread, so the pick lands in this guarded slot and
    /// `pollBrowse` moves it into the field on the next frame. The lock is a
    /// spinlock for the same reason `ops/log_buffer.zig` uses one: SDL's
    /// callback thread has no `std.Io` to hand a `std.Io.Mutex`, and the
    /// critical section is one uncontended `memcpy` of a path.
    const Picked = struct {
        var locked: std.atomic.Value(bool) = .init(false);
        var buffer: [path_capacity]u8 = undefined;
        var len: usize = 0;
        var ready: bool = false;

        fn lock() void {
            while (locked.swap(true, .acquire)) std.atomic.spinLoopHint();
        }

        fn unlock() void {
            locked.store(false, .release);
        }

        fn deliver(path: []const u8) void {
            lock();
            defer unlock();
            const count = @min(path.len, buffer.len - 1);
            @memcpy(buffer[0..count], path[0..count]);
            len = count;
            ready = true;
        }

        fn take(out: []u8) ?[]const u8 {
            lock();
            defer unlock();
            if (!ready) return null;
            ready = false;
            const count = @min(len, out.len);
            @memcpy(out[0..count], buffer[0..count]);
            return out[0..count];
        }
    };

    fn browse(self: *Welcome, ctx: *Context) void {
        if (!has_folder_dialog) return;
        self.browsing = true;
        const start: ?[:0]const u8 = null;
        sdl3.dialog.showOpenFolder(void, folderPicked, null, ctx.window.handle, start, false);
    }

    fn folderPicked(_: ?*void, file_list: ?[]const [*:0]const u8, _: ?usize, err: bool) void {
        if (err) {
            Picked.deliver("");
            return;
        }
        const list = file_list orelse {
            Picked.deliver("");
            return;
        };
        if (list.len == 0) {
            Picked.deliver("");
            return;
        }
        Picked.deliver(std.mem.span(list[0]));
    }

    fn pollBrowse(self: *Welcome) void {
        if (!has_folder_dialog or !self.browsing) return;
        var buffer: [path_capacity]u8 = undefined;
        const picked = Picked.take(&buffer) orelse return;
        self.browsing = false;
        if (picked.len == 0) return; // cancelled
        setBuffer(&self.open_buffer, picked);
        self.openPath(picked);
    }
};

// ─── Small shared pieces ─────────────────────────────────────────────────────

/// A column of the two-column layout: exactly `width` wide, so the wider half
/// cannot steal the other's space.
fn columnOpts(width: f32, key: usize) dvui.Options {
    return .{
        .min_size_content = .{ .w = width, .h = 0 },
        .max_size_content = .{ .w = width, .h = dvui.max_float_safe },
        .expand = .vertical,
        .id_extra = key,
    };
}

/// Text that wraps at the column's width instead of being clipped — every
/// sentence here is written by a template author or by the file system, so none
/// of them can be assumed to fit.
fn wrapped(src: std.builtin.SourceLocation, key: usize, text: []const u8, font: dvui.Font, color: dvui.Color) void {
    // ⚠ **The block rounds its OWN height.** A paragraph is n x a font's line
    // box, the line box is fractional (14.30, 15.60, 16.90 logical px in this
    // face), and everything laid out under it then starts on a fraction that no
    // amount of snapping the thing below can undo — which was every remaining
    // `snapped` finding on this sheet at 175 % and 2.0. `ds.snapHeightBox` pins
    // the height to what the block measured last frame, rounded.
    var block = ds.snapHeightBox(src, key);
    defer block.deinit();
    var text_layout = dvui.textLayout(src, .{ .break_lines = true }, .{
        .expand = .horizontal,
        .background = false,
        .padding = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .font = font,
        .color_text = .{ .color = color },
        .id_extra = key,
    });
    defer text_layout.deinit();
    text_layout.addText(text, .{});
}

/// A card's heading. `key` disambiguates the shared `@src()` when several are
/// drawn under the same parent (dvui derives a widget's id from the call site
/// plus its parent, so two calls from one helper collide without it).
fn sectionTitle(key: usize, text: []const u8) void {
    const theme = ds.tokens.current;
    // Snapped for the same reason `wrapped` is: a heading's height is its font's
    // line box, and the card's whole stack starts under it.
    var block = ds.snapHeightBox(@src(), key);
    defer block.deinit();
    dvui.labelNoFmt(@src(), text, .{}, .{
        .font = ds.fontSemibold(theme.font_size_lg),
        .color_text = .{ .color = theme.text_primary },
        .expand = .horizontal,
        .id_extra = key,
    });
}

/// The label above a text field; `key` as in `sectionTitle`.
fn fieldLabel(key: usize, text: []const u8) void {
    const theme = ds.tokens.current;
    var block = ds.snapHeightBox(@src(), key);
    defer block.deinit();
    dvui.labelNoFmt(@src(), text, .{}, .{
        .font = ds.fontMedium(theme.font_size_md),
        .color_text = .{ .color = theme.text_secondary },
        .id_extra = key,
    });
}

/// A note (`is_error` paints it in the destructive colour).
///
/// A banner is a PANEL, so its tint is `statusWash` and its ink
/// `onStatusSoft` of the same base (dvui-ds `8fa44bc`). It used to be
/// `tint.opacity(0.10)` over the background, which is the trap the design
/// system's whole accent pass was about: at a low alpha over a near-black
/// surface every hue composites to the same murky slate, so the error banner
/// and the note banner were nearly the same colour. This slipped past
/// `theme_accent_tests` because the composite went through a local called
/// `tint` first — the rule now greps the SINK as well as the expression.
///
/// Answers the banner's rect, physical (what `dvui.scrollTo` takes).
fn drawBanner(text: []const u8, is_error: bool) dvui.Rect.Physical {
    const theme = ds.tokens.current;
    const tint = if (is_error) theme.destructive else theme.accent;
    var banner = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
        .id_extra = @intFromBool(is_error),
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.statusWash(tint) },
        .color_border = .{ .color = tint },
        .border = ds.border(theme.border_width),
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.paddingXY(theme.space_md, theme.space_sm),
    });
    defer banner.deinit();
    wrapped(@src(), @intFromBool(is_error), text, ds.font(theme.font_size_md), theme.onStatusSoft(tint));
    return banner.data().rectScale().r;
}

/// What a text field reported this frame.
const FieldResult = struct {
    enter_pressed: bool,
    focused: bool,
    /// The entry's widget id (what `dvui.focusWidget` takes).
    id: dvui.Id,
};

/// One of the sheet's text fields — **the design system's `textInput`, straight**.
///
/// It used to be a hand-rolled `dvui.TextEntryWidget` built from
/// `ds.textInput(…).inputOpts(…)`, because the DS builder only drew and this
/// sheet needs the Enter key (Enter in the name field creates the project). That
/// bypass is what let the two halves drift: the DS's `draw()` was the only place
/// that could state the entry's box, and the box it did NOT state is what cut
/// the folder placeholder's descenders off (dvui-ds `0c43a12`). `draw()` reports
/// Enter, focus and the entry's own id now, so there is one door
/// (dvui-ds `9c6267e`).
fn textField(
    src: std.builtin.SourceLocation,
    id_extra: usize,
    buffer: []u8,
    placeholder: []const u8,
) FieldResult {
    const field = ds.textInput(src, buffer)
        .size(.md)
        .idExtra(id_extra)
        .placeholder(placeholder)
        .expand(.horizontal)
        .draw();

    // **Tell the dump what this field shows and what box that needs**, in the
    // font it draws it in — the lint has no font and cannot measure a glyph
    // (`ui_lint.clipped`, `ui_dump.noteTextBox`). The numbers are measured OF
    // THE ENTRY'S CONTENT RECT, so the padding the entry hands its inner text
    // layout is part of them: dvui's capture cannot see an inset a widget gives
    // a child.
    const shown = if (trimmed(buffer).len > 0) trimmed(buffer) else placeholder;
    const options = ds.textInput(src, buffer).size(.md).inputOpts(ds.tokens.current.border_input);
    const box = options.fontGet().textSize(shown);
    const pad = options.paddingGet();
    ui_dump.noteTextBox(field.id.asU64(), shown, box.w + pad.x + pad.w, box.h + pad.y + pad.h);

    return .{ .enter_pressed = field.enter_pressed, .focused = field.focused, .id = field.id };
}

/// Overwrite a NUL-terminated field buffer with `text` (clipped to fit).
fn setBuffer(buffer: []u8, text: []const u8) void {
    @memset(buffer, 0);
    const count = @min(text.len, buffer.len - 1);
    @memcpy(buffer[0..count], text[0..count]);
}

fn trimmed(buffer: []const u8) []const u8 {
    return std.mem.trim(u8, std.mem.sliceTo(buffer, 0), " \t\r\n\"");
}

/// `<dir>/project.json` exists.
pub fn isProject(allocator: Allocator, io: std.Io, dir: []const u8) bool {
    const path = std.fs.path.join(allocator, &.{ dir, manifest_mod.file_name }) catch return false;
    defer allocator.free(path);
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Something — a file or a folder — is at `path`.
fn pathExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// `path` exists and is a directory.
pub fn isDirectory(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .directory;
}

/// A project name as a folder name: spaces and separators become `-`, anything
/// a file system dislikes is dropped, and the result is trimmed of dashes.
/// An all-punctuation name yields "".
pub fn folderName(buffer: []u8, name: []const u8) []const u8 {
    var length: usize = 0;
    var last_was_dash = true; // suppresses a leading dash
    for (name) |byte| {
        if (length == buffer.len) break;
        const keep: u8 = switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '.' => byte,
            else => '-',
        };
        if (keep == '-') {
            if (last_was_dash) continue;
            last_was_dash = true;
        } else {
            last_was_dash = false;
        }
        buffer[length] = keep;
        length += 1;
    }
    return std.mem.trim(u8, buffer[0..length], "-.");
}

/// A template's id as a heading: `empty` → "Empty", `sandbox3d` → "Sandbox 3D",
/// `top_down_2d` → "Top Down 2D". Written into `buffer` (64 bytes is enough for
/// any template id); an id that does not fit comes back unchanged.
pub fn prettyTemplateName(buffer: []u8, id: []const u8) []const u8 {
    var length: usize = 0;
    var previous_digit = false;
    var start_of_word = true;
    for (id, 0..) |byte, index| {
        if (length + 1 >= buffer.len) return id;
        if (byte == '_' or byte == '-' or byte == ' ') {
            if (length > 0 and buffer[length - 1] != ' ') {
                buffer[length] = ' ';
                length += 1;
            }
            start_of_word = true;
            previous_digit = false;
            continue;
        }
        const is_digit = std.ascii.isDigit(byte);
        // A digit run starts a new word ("sandbox3d" → "sandbox 3d").
        if (is_digit and !previous_digit and length > 0 and buffer[length - 1] != ' ') {
            buffer[length] = ' ';
            length += 1;
            start_of_word = true;
        }
        // A dimension suffix reads as "3D", not "3d".
        const dimension_suffix = previous_digit and (byte == 'd' or byte == 'D') and
            (index + 1 == id.len or id[index + 1] == '_' or id[index + 1] == '-' or id[index + 1] == ' ');
        buffer[length] = if (start_of_word or dimension_suffix) std.ascii.toUpper(byte) else byte;
        length += 1;
        start_of_word = false;
        previous_digit = is_digit;
    }
    return std.mem.trim(u8, buffer[0..length], " ");
}

/// The content width `drawNewProject` hands each of `count` template cards,
/// given `row_width` (the horizontal box's `contentRect().w`), so every card
/// fits the row with no overflow.
///
/// `drawTemplateCard`'s box passes this value as `min/max_size_content.w`,
/// which dvui measures as CONTENT size and then adds the card's own padding
/// and border on top (`Options.min_sizeGet`: "padding/border/margin will be
/// added to this") — so a per-card share of `row_width` has to leave room for
/// that overhead, or the last card in the row quietly overflows off the edge
/// of the "New project" panel once there are enough templates to make it bite
/// (four, `templates.all` as of this comment: found by reading a real capture
/// of the sheet, not by a test — the round-trip and card-buffer tests never
/// render a pixel). `welcome_tests.zig` checks the invariant this function
/// exists to hold: `count` cards at this width, plus their chrome and the
/// gaps between them, sum to at most `row_width`.
/// **Narrowest a template card's CONTENT may be**, in logical pixels.
///
/// A card holds a pretty name, a one-line description and a "Controls:" line,
/// all wrapped. Under this the wrap starts landing inside words rather than
/// between them, which the live drive found at 175 % on a 1280 px window and no
/// layout rule can report (the text is not cut off — it is broken).
/// `templatesPerRow` chooses the number of columns that keeps every card above
/// it, down to one. 150 at an 11 px body, 180 at 13 px: the same words per line.
pub const min_card_content_width: f32 = 180;

/// How many template cards fit one row of `row_width` while every card clears
/// `min_card_content_width` — the whole gallery when it fits, one when nothing
/// does. `drawNewProject` then draws `ceil(count / per_row)` rows.
pub fn templatesPerRow(row_width: f32, count: usize) usize {
    if (count <= 1) return 1;
    var per_row = count;
    while (per_row > 1) : (per_row -= 1) {
        if (templateCardWidth(row_width, per_row) >= min_card_content_width) break;
    }
    return per_row;
}

pub fn templateCardWidth(row_width: f32, count: usize) f32 {
    const theme = ds.tokens.current;
    const n: f32 = @floatFromInt(count);
    const chrome = 2 * (theme.space_md + theme.border_width);
    const share = @max(0, (row_width - theme.space_sm * (n - 1)) / n - chrome);
    // ⚠ **Snapped DOWN.** An equal share of a row is a fraction three times out
    // of four, and each card's left edge is the sum of the ones before it — so
    // the second card sat a quarter of a physical pixel out at 175 %, the third
    // a half and the fourth three quarters. Rounding each card down leaves the
    // slack at the END of the row, where no edge follows it.
    //
    // Outside a frame there is no window scale to snap against and the raw share
    // is the answer — this is a `pub fn` with a unit test on it
    // (`welcome_tests.zig`), and a layout helper has no business crashing one.
    if (dvui.current_window == null) return share;
    return layout.snapDown(share);
}

test {
    _ = @import("welcome_tests.zig");
    _ = @import("recent_tests.zig");
}
