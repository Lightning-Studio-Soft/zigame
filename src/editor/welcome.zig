//! The welcome sheet: what the window shows before a project is open.
//! Double-clicking `zigame.exe` lands here, as does `zigame editor <dir>` on a
//! folder that is not a project (docs/EDITOR.md → "The first screen").
//!
//! It fills the window (the two panes only exist once a project is open). On
//! top, always: the wordmark and the version, then the actions — **New
//! project**, **Open folder…** (the system's folder picker), **Examples**,
//! **What zigame can do** (`features_sheet.zig`) and **Documentation**. Under
//! them, one page at a time:
//!
//! 1. **Recent projects** (`welcome_recent.zig`) — the projects this person
//!    opened, newest first, in their own scrolling box: name, short path, when.
//!    The ones whose folder is gone, or no longer a project, fold into ONE line
//!    ("20 recent projects can't be found", Show / Remove all); each can be
//!    removed or found again by picking the folder it moved to (`locate`). A
//!    search field once the list is long. Removing forgets, never deletes.
//! 2. **New project** — name, location, a template gallery in its own scrolling
//!    box (`project/templates.zig`, so a template added there appears here with
//!    no change) and Create, which runs the `zigame new` path (template + `git
//!    init` + first commit) and opens the result.
//! 3. **Examples** — the finished example games (`templates.examples`), each
//!    with **Open a copy**: a fresh project in the Location folder, numbered
//!    when the name is taken, never the embedded original (`openExample`).
//!
//! The first page is Recent projects. When nothing was ever opened it holds one button
//! instead, "Make my first game" (`makeFirstGame`: no form, Enter is enough). Esc goes
//! back to it.
//!
//! **It fits.** Nothing on a page grows the sheet: the list and the galleries
//! take the height that is left and scroll inside it, so the actions and the
//! first rows are on screen at every window size down to the smallest
//! (`welcome_fit_tests.zig` measures 646 x 360 up to 1920 x 1080 at 175 %).
//!
//! **It moves.** Rows that are removed, filtered or folded away ease out, the
//! ones that appear ease in, a page or a message fades in, and hover eases —
//! the design system's motion tokens (`ds.motion`). The editor's Reduced
//! motion (`ds.motion.reduced`, docs/EDITOR.md → "Motion") makes every one
//! of them instant.
//!
//! Everything that decides something lives in a plain method — `openPath`,
//! `createProject`, `removeRecent`, `answer`, `folderName` — so the tests drive
//! the whole state machine with no window, and nothing here ever shows a real
//! dialog or opens a browser in a test: those go through `Desktop`, which a
//! test hands a `Recorder`. `draw` only renders and calls those; the frame loop
//! (`game.zig`) polls `takeOpened()` at the end of a frame and starts the
//! project runtime.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const sdl3 = @import("sdl3");
const project_mod = @import("../project/project.zig");
const manifest_mod = @import("../project/manifest.zig");
const templates = @import("../project/templates.zig");
const runtimes = @import("../package/runtimes.zig");
const version = @import("../version.zig");
const recent = @import("recent.zig");
const welcome_recent = @import("welcome_recent.zig");
const welcome_pages = @import("welcome_pages.zig");
const engine_card = @import("engine_card.zig");
const welcome_settings = @import("welcome_settings.zig");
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
/// (`SDL_ShowOpenFolderDialog`). Without it a typed path is the only way.
pub const has_folder_dialog = @hasDecl(sdl3, "dialog") and @hasDecl(sdl3.dialog, "showOpenFolder");

/// Widest the sheet's content column gets, in logical pixels: wide enough for
/// four template cards in a row, narrow enough that a recent row's name, path
/// and age read as one line on a big window.
const page_max_width: f32 = 1040;
/// Below this (logical px of window height) the tagline under the wordmark is
/// left out: on a 1280 x 720 window at 175 % its line is a recent row.
const tagline_min_height: f32 = 520;
/// Longest project name / path a field takes.
const name_capacity = 96;
pub const path_capacity = 512;
/// Longest search.
pub const search_capacity = 64;
/// How many numbered copies of one example "Open a copy" tries before it
/// says every name is taken.
const max_copies: usize = 99;
/// How far up the folder tree "Open folder…" looks for the project a picked
/// folder is inside (an `assets/` folder picked by mistake).
const max_parent_steps: usize = 16;

/// Each example card's "Open a copy" button, by tag (a test presses them).
pub const example_tags = [_][]const u8{ "welcome-example-0", "welcome-example-1", "welcome-example-2", "welcome-example-3", "welcome-example-4", "welcome-example-5" };

comptime {
    // One tag per example: a seventh example needs a seventh tag here.
    if (templates.examples.len > example_tags.len) @compileError("add a tag to welcome.example_tags");
}

/// Each template card, by tag (a test walks to them with Tab).
pub const template_tags = [_][]const u8{ "welcome-template-0", "welcome-template-1", "welcome-template-2", "welcome-template-3", "welcome-template-4", "welcome-template-5", "welcome-template-6", "welcome-template-7" };

comptime {
    // One tag per template: a ninth template needs a ninth tag here.
    if (templates.all.len > template_tags.len) @compileError("add a tag to welcome.template_tags");
}

/// The controls a test finds by tag.
pub const tags = struct {
    pub const new_project = "welcome-new-project";
    pub const open_folder = "welcome-open-folder";
    pub const examples = "welcome-examples";
    pub const features = "welcome-features";
    pub const docs = "welcome-docs";
    pub const back = "welcome-back";
    pub const create = "welcome-create";
    pub const first_game = "welcome-first-game";
    pub const browse_location = "welcome-browse-location";
    pub const offer = "welcome-offer";
    pub const path_field = "welcome-path";
    pub const search = "welcome-search";
    pub const search_clear = "welcome-search-clear";
    pub const recent_list = "welcome-recent-list";
    pub const gone_toggle = "welcome-gone-toggle";
    pub const gone_remove_all = "welcome-gone-remove-all";
    /// The box Show opens under the folded line.
    pub const gone_list = "welcome-gone-list";
    pub const gallery = "welcome-gallery";
};

/// Where the Documentation button goes: the docs of the release this build
/// descends from, in the engine's own repository. Opened in the person's
/// browser by their click; the editor itself sends nothing.
pub const docs_url = runtimes.release_repository ++ "/tree/v" ++ version.engine ++ "/docs";

/// Which page of the sheet is up.
pub const Page = enum { home, new_project, examples };

/// What became of a remembered folder.
pub const Found = enum {
    /// A folder with a `project.json`.
    present,
    /// No folder there any more (moved, deleted, a drive not plugged in).
    missing,
    /// A folder, but not a project any more.
    not_project,
};

/// How a remembered folder is checked; a test or a measurement hands its own,
/// so a fixture list needs no folders on the machine taking it.
pub const Probe = *const fn (io: std.Io, allocator: Allocator, path: []const u8) Found;

/// One recent project as the sheet shows it.
pub const Row = struct {
    /// Borrowed from `Welcome.recent` or the sheet's arena.
    entry: recent.Entry,
    found: Found,
    /// Forgotten this session: the file no longer lists it, and the row eases
    /// out (it stays here, so nothing else moves under the pointer).
    removed: bool = false,
    /// The row eases in on its next frame (a moved project just found).
    appear: bool = false,
    /// Stable for the row's whole life, for its motion and its hover.
    key: u64,
};

/// What a folder pick is for.
pub const Purpose = union(enum) {
    /// "Open folder…": open it, or say what it is.
    open,
    /// The New project page's Location.
    location,
    /// Find the recent project in `rows[index]` at the folder it moved to.
    locate: usize,
};

/// One request to the system's folder picker.
pub const PickRequest = struct {
    purpose: Purpose,
    /// Where the picker starts, or null for the system's choice. Valid for the
    /// call only.
    start: ?[]const u8,
};

/// What the picker answered.
pub const Answer = union(enum) {
    picked: []const u8,
    cancelled,
    /// The picker could not open (no portal on a Linux desktop, say).
    failed,
};

/// **What the sheet asks of the desktop**: a folder from the system's picker,
/// a page in the person's browser. Null in `Options` is the real desktop — and,
/// in a test build, nothing at all: a test that wants to see what was asked
/// hands a `Recorder` and answers with `Welcome.answer`.
pub const Desktop = struct {
    context: *anyopaque,
    pickFolder: *const fn (context: *anyopaque, request: PickRequest) void,
    openPage: *const fn (context: *anyopaque, url: []const u8) void,
};

/// A `Desktop` that only writes down what it was asked.
pub const Recorder = struct {
    picks: usize = 0,
    last_purpose: ?Purpose = null,
    start_buffer: [path_capacity]u8 = undefined,
    start_len: usize = 0,
    has_start: bool = false,
    pages: usize = 0,
    page_buffer: [256]u8 = undefined,
    page_len: usize = 0,

    pub fn desktop(self: *Recorder) Desktop {
        return .{ .context = self, .pickFolder = pickFolder, .openPage = openPage };
    }

    /// Where the last pick asked the picker to start, or null.
    pub fn lastStart(self: *const Recorder) ?[]const u8 {
        return if (self.has_start) self.start_buffer[0..self.start_len] else null;
    }

    /// The last page opened.
    pub fn lastPage(self: *const Recorder) []const u8 {
        return self.page_buffer[0..self.page_len];
    }

    fn pickFolder(context: *anyopaque, request: PickRequest) void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        self.picks += 1;
        self.last_purpose = request.purpose;
        self.has_start = request.start != null;
        if (request.start) |start| {
            self.start_len = @min(start.len, self.start_buffer.len);
            @memcpy(self.start_buffer[0..self.start_len], start[0..self.start_len]);
        }
    }

    fn openPage(context: *anyopaque, url: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        self.pages += 1;
        self.page_len = @min(url.len, self.page_buffer.len);
        @memcpy(self.page_buffer[0..self.page_len], url[0..self.page_len]);
    }
};

/// What the sheet is telling the user right now.
pub const Status = struct {
    text: []const u8,
    is_error: bool,
    /// Where it is said. A form's refusal is said beside what it is about:
    /// the banner at the top of the sheet is out of view whenever the person
    /// looks at the bottom of a page (the clean-account live gate, 2026-09-27).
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
    /// Under the actions (Open folder… and the typed path).
    open,
    /// Under the example cards (Open a copy refused).
    examples,
};

/// **What the sheet offers to do about a folder that is not a project**, as a
/// button under its message (`acceptOffer`).
pub const Offer = union(enum) {
    /// An empty folder: make the project in it.
    make_here: []const u8,
    /// A folder with other things in it: make the project in a new folder
    /// inside it, never over what is there.
    make_inside: []const u8,
    /// A folder inside a project: open that project.
    open_project: []const u8,

    pub fn label(self: Offer) []const u8 {
        return switch (self) {
            .make_here => "Make a new project here",
            .make_inside => "Make a new project inside it",
            .open_project => "Open that project",
        };
    }
};

/// What a picked or typed folder turned out to be.
pub const FolderKind = union(enum) {
    project,
    missing,
    file,
    empty,
    /// A folder with no `project.json` and something in it.
    other,
    /// A folder inside the project at this root.
    inside: []const u8,
};

pub const Options = struct {
    /// A note under the header, e.g. why `zigame editor <dir>` did not open.
    notice: ?[]const u8 = null,
    /// Prefills the typed-path field (and shows it).
    open_path: ?[]const u8 = null,
    /// How `Create` makes the project; tests turn git off.
    create: project_mod.CreateOptions = .{},
    /// Where the recent-project list is read from and written back to. Null is
    /// this user's real one; a path that does not exist is an empty list.
    ///
    /// ⚠ The headless pane dump (`ui_dump.WelcomeScene`) names a file that
    /// cannot exist, and `location` a fixed string, because **a measurement of
    /// this sheet must not depend on the machine taking it**: the real defaults
    /// are this user's recent projects and this user's home directory, so a
    /// committed fixture would be a picture of one developer's desktop.
    recent_file: ?[]const u8 = null,
    /// Prefills the "Location" field. Null is `user_paths.projectsDir`.
    location: ?[]const u8 = null,
    /// The folder a row writes as `~`. Null is this user's home.
    home: ?[]const u8 = null,
    /// How a remembered folder is checked. Null is the file system.
    probe: ?Probe = null,
    /// "Now", for the "3 hours ago" captions. Null is the wall clock.
    now: ?i64 = null,
    /// The folder picker and the browser. Null is the system's (nothing in a
    /// test build).
    desktop: ?Desktop = null,
    /// The first page. Null is the home page: the recent list, or the button that
    /// makes a first game when nothing was ever opened.
    page: ?Page = null,
};

pub const Welcome = struct {
    allocator: Allocator,
    io: std.Io,
    /// Owns `notice`, `status.text`, `opened`, `rows` and every path below.
    arena: std.heap.ArenaAllocator,
    /// The remembered projects, as the file has them (newest first).
    recent: recent.List,
    /// What the sheet shows of them, in the same order (`buildRows`).
    rows: []Row = &.{},
    /// Where `recent` is written back to after a remove or a relocate; null
    /// keeps the changes for this session only (a test build with no file).
    recent_path: ?[]const u8 = null,
    /// The folder a row writes as `~` ("" for none).
    home_dir: []const u8 = "",
    probe: Probe,
    /// Wall-clock seconds at init, for the "3 hours ago" captions.
    now: i64,

    page: Page = .home,
    /// A page change not yet drawn: its first frame starts the fade.
    page_changed: bool = false,

    name_buffer: [name_capacity]u8 = @splat(0),
    location_buffer: [path_capacity]u8 = @splat(0),
    open_buffer: [path_capacity]u8 = @splat(0),
    search_buffer: [search_capacity]u8 = @splat(0),
    /// The project the keys are on, counted through what the search leaves, and
    /// whether they came to it this frame.
    search_at: ?usize = null,
    search_follow: bool = false,
    /// Index into `templates.all`.
    template: usize = 0,
    /// The New project page creates exactly this folder (an empty one the
    /// person picked) instead of `<location>/<name>`.
    fixed_folder: ?[]const u8 = null,

    /// The rows that can't be found are listed, not folded into one line.
    show_gone: bool = false,
    /// The typed-path field under the actions is shown: a path came from the
    /// command line, or the system's picker is not there.
    show_path_field: bool = false,

    notice: ?[]const u8 = null,
    status: ?Status = null,
    /// What the status offers to do (`acceptOffer`).
    offer: ?Offer = null,
    /// Set by `openPath` / `createProject`; the frame loop takes it.
    opened: ?[]const u8 = null,
    /// The project picked runs on a version that is not on this computer:
    /// this card takes the sheet's place until it is answered (`askEngine`).
    engine: ?engine_card.Card = null,
    /// The version the header names: this build's. A test that plays a
    /// newer zigame sets the one it plays.
    shown_version: []const u8 = version.engine,
    create_options: project_mod.CreateOptions,
    desktop: ?Desktop = null,
    /// A folder picker is open and its answer has not come back.
    asking: ?Purpose = null,
    /// The frame being drawn, for the folder picker's parent window. Null
    /// outside `drawSheet` (a test calling `pick` straight).
    frame_ctx: ?*Context = null,
    /// A status arrived and has not been drawn yet: the frame that first draws
    /// it brings it on screen (`drawStatusAt`) and fades it in.
    status_unseen: bool = false,
    /// The Name field takes the keyboard on the next frame (dvui scrolls a
    /// focused widget into view): when the New project page opens, so a
    /// newcomer types the game's name at once (the first-hour walk,
    /// 2026-12-05), and when Create refused the name.
    focus_name: bool = false,
    /// "Make my first game" takes the keyboard on the next frame: Enter is enough.
    focus_first: bool = false,
    /// Where "Make my first game" puts it, once looked up (`firstGame`).
    first_game: ?Copy = null,
    /// The page column drawn this frame, and the sheet's height under the
    /// title bar: what `roomFor` measures against.
    page_id: dvui.Id = .zero,
    sheet_height: f32 = 0,
    /// The title bar with no OS window behind it, for a test's frame
    /// (`drawSheet` with `chrome` false draws none).
    title_bar: bool = false,
    /// Settings over this screen (the title bar's gear, `Ctrl+,`).
    settings: welcome_settings.Settings = .{},

    /// Build the sheet: load the recent list, check every remembered folder
    /// once, fill the location field with the default projects folder and pick
    /// the first page.
    pub fn init(allocator: Allocator, io: std.Io, options: Options) Welcome {
        var sheet: Welcome = .{
            .allocator = allocator,
            .io = io,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .recent = if (options.recent_file) |file| recent.loadFile(allocator, io, file) else recent.load(allocator, io),
            .probe = options.probe orelse probeFolder,
            .now = options.now orelse recent.nowSeconds(io),
            .create_options = options.create,
            .desktop = options.desktop,
        };
        if (options.recent_file) |file| {
            sheet.recent_path = sheet.own(file);
        } else if (recent.filePath(allocator)) |file| {
            defer allocator.free(file);
            sheet.recent_path = sheet.own(file);
        }
        if (options.home) |home| {
            sheet.home_dir = sheet.own(home);
        } else if (user_paths.homeDir(allocator)) |home| {
            defer allocator.free(home);
            sheet.home_dir = sheet.own(home);
        }
        sheet.reload();
        if (options.notice) |text| sheet.notice = sheet.own(text);
        if (options.open_path) |text| {
            setBuffer(&sheet.open_buffer, text);
            sheet.show_path_field = true;
        }
        if (!has_folder_dialog) sheet.show_path_field = true;
        // The default template is the one a new user wants to see move.
        for (templates.all, 0..) |template, index| {
            if (std.mem.eql(u8, template.name, "sandbox3d")) sheet.template = index;
        }
        if (options.location) |fixed| {
            setBuffer(&sheet.location_buffer, fixed);
        } else if (user_paths.projectsDir(allocator)) |location| {
            defer allocator.free(location);
            setBuffer(&sheet.location_buffer, location);
        }
        sheet.page = options.page orelse .home;
        // With nothing that can be found, the ones that can't are all there is.
        sheet.show_gone = sheet.goneCount() > 0 and sheet.goneCount() == sheet.listedCount();
        sheet.focus_name = sheet.page == .new_project;
        sheet.focus_first = sheet.isFirst();
        return sheet;
    }

    /// Whether nothing was ever opened here: the first page makes a game then, without
    /// a form (`welcome_pages.drawFirst`).
    pub fn isFirst(self: *const Welcome) bool {
        return self.rows.len == 0;
    }

    pub fn deinit(self: *Welcome) void {
        if (self.engine) |*card| card.deinit();
        self.settings.deinit(self.allocator);
        self.recent.deinit();
        self.arena.deinit();
    }

    /// The project the user chose, if any. The path stays valid until `deinit`.
    pub fn takeOpened(self: *Welcome) ?[]const u8 {
        const path = self.opened orelse return null;
        self.opened = null;
        return path;
    }

    /// Ask about the version `question`'s project runs on, over the pages.
    pub fn askEngine(self: *Welcome, versions: *engine_card.Versions, question: engine_card.Versions.Question) void {
        if (self.engine) |*card| card.deinit();
        self.engine = engine_card.Card.init(versions, question) catch null;
    }

    /// Draw the card and do what it answers.
    fn drawEngine(self: *Welcome, card: *engine_card.Card) void {
        switch (card.draw()) {
            // The frame loop closes the window on `versions.leave`.
            .stay, .leave => return,
            .open_here => self.opened = self.own(card.question.project),
            .back => {},
        }
        card.deinit();
        self.engine = null;
        self.page_changed = true;
    }

    // ─── The state machine (no dvui below this line) ─────────────────────────

    /// Sort the remembered projects newest first and check every folder again.
    /// `init` calls it; a test that changed `recent` calls it too.
    pub fn reload(self: *Welcome) void {
        self.recent.sortNewestFirst();
        const items = self.recent.items();
        const rows = self.arena.allocator().alloc(Row, items.len) catch {
            self.rows = &.{};
            return;
        };
        for (items, rows) |entry, *row| {
            row.* = .{ .entry = entry, .found = self.probe(self.io, self.allocator, entry.path), .key = rowKey(entry.path) };
        }
        self.rows = rows;
    }

    /// The rows still listed (not removed this session).
    pub fn listedCount(self: *const Welcome) usize {
        var count: usize = 0;
        for (self.rows) |row| count += @intFromBool(!row.removed);
        return count;
    }

    /// The listed rows whose folder can't be found.
    pub fn goneCount(self: *const Welcome) usize {
        var count: usize = 0;
        for (self.rows) |row| count += @intFromBool(!row.removed and row.found != .present);
        return count;
    }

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

    /// The typed search, trimmed.
    pub fn searchText(self: *const Welcome) []const u8 {
        return trimmed(&self.search_buffer);
    }

    /// Whether row `index` is shown: still listed, found (or the folded group
    /// is open), and answering the search.
    pub fn rowShown(self: *const Welcome, index: usize) bool {
        if (index >= self.rows.len) return false;
        const row = self.rows[index];
        if (row.removed) return false;
        if (row.found != .present and !self.show_gone) return false;
        return recent.matches(row.entry, self.searchText());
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

    /// Show `page`. A message about another page goes; the New project page
    /// hands the keyboard to Name.
    pub fn goTo(self: *Welcome, page: Page) void {
        if (self.page == page) return;
        self.page = page;
        self.page_changed = true;
        if (page == .new_project) self.focus_name = true;
        if (self.status) |status| {
            if (status.place != .top) self.clearStatus();
        }
    }

    /// Where `Create` would put the project: the folder the person picked to
    /// make it in, else `<location>/<folder name>`, absolute, `~` expanded.
    /// Caller frees. Null when either half is missing.
    pub fn plannedPath(self: *Welcome, allocator: Allocator) ?[]u8 {
        if (self.fixed_folder) |folder| return allocator.dupe(u8, folder) catch null;
        const name = self.nameText();
        if (name.len == 0) return null;
        var folder_buffer: [name_capacity]u8 = undefined;
        const folder = folderName(&folder_buffer, name);
        if (folder.len == 0) return null;
        const location = self.expandWith(allocator, self.locationText()) orelse return null;
        defer allocator.free(location);
        return std.fs.path.join(allocator, &.{ location, folder }) catch null;
    }

    /// Open the folder at `raw` (`~` expanded, trimmed) when it is a project;
    /// otherwise say what it is, and offer what can be done about it (`offer`).
    pub fn openPath(self: *Welcome, raw: []const u8) void {
        const text = std.mem.trim(u8, raw, " \t\r\n\"");
        if (text.len == 0) {
            self.failAt(.open, "Type the folder of a zigame project, or pick one with Open folder….", .{});
            return;
        }
        const path = self.expand(text) orelse {
            self.failAt(.open, "That path could not be resolved.", .{});
            return;
        };
        switch (self.classify(path)) {
            .project => {
                self.opened = path;
                self.clearStatus();
            },
            .missing => self.failAt(.open, "No such folder: {s}", .{path}),
            .file => self.failAt(.open, "{s} is a file, not a folder.", .{path}),
            .empty => {
                self.noteAt(.open, "{s} is not a zigame project yet: the folder is empty.", .{path});
                self.offer = .{ .make_here = path };
            },
            .other => {
                self.noteAt(.open, "{s} is not a zigame project (it has no {s}).", .{ path, manifest_mod.file_name });
                self.offer = .{ .make_inside = path };
            },
            .inside => |root| {
                self.noteAt(.open, "{s} is inside the project {s}, at {s}.", .{ path, self.projectName(root), root });
                self.offer = .{ .open_project = root };
            },
        }
    }

    /// Do what the status offered: make a project in the folder (the New
    /// project page, pointed at it), or open the project it is inside.
    pub fn acceptOffer(self: *Welcome) void {
        const offer = self.offer orelse return;
        self.offer = null;
        switch (offer) {
            .make_here => |folder| {
                self.clearStatus();
                self.fixed_folder = folder;
                var title_buffer: [64]u8 = undefined;
                setBuffer(&self.name_buffer, prettyTemplateName(&title_buffer, std.fs.path.basename(folder)));
                self.goTo(.new_project);
                self.focus_name = true;
            },
            .make_inside => |folder| {
                self.clearStatus();
                self.fixed_folder = null;
                setBuffer(&self.location_buffer, folder);
                self.goTo(.new_project);
                self.focus_name = true;
            },
            .open_project => |root| self.openPath(root),
        }
    }

    /// The New project page creates in `<location>/<name>` again, not in the
    /// folder the person picked.
    pub fn changeFolder(self: *Welcome) void {
        const folder = self.fixed_folder orelse return;
        self.fixed_folder = null;
        if (std.fs.path.dirname(folder)) |parent| setBuffer(&self.location_buffer, parent);
    }

    /// **The first game, at one click**: an empty world called "My First Game" in the
    /// projects folder ("My First Game 2" where that is taken), and it opens.
    pub fn makeFirstGame(self: *Welcome) void {
        const place = self.firstGame() orelse {
            self.failAt(.create, "zigame has no folder to put it in: choose one with New project.", .{});
            return;
        };
        var project = project_mod.Project.createWithOptions(self.allocator, place.path, "empty", place.name, self.create_options) catch |err| {
            log.warn("the first game was not made at {s}: {s}", .{ place.path, @errorName(err) });
            const folder = std.fs.path.dirname(place.path) orelse place.path;
            switch (err) {
                error.NoSpaceLeft => self.failAt(.create, "There is no room left on this disk. Make some, then try again.", .{}),
                else => self.failAt(.create, "zigame could not write in {s}. Choose another folder with New project.", .{folder}),
            }
            return;
        };
        defer project.deinit();
        log.info("made the first game at {s}", .{project.root});
        trusted_projects.trustNewProject(self.allocator, self.io, project.root);
        self.opened = self.own(project.root);
        self.clearStatus();
    }

    /// Where `makeFirstGame` puts it, and what it is called. Owned by the sheet's arena;
    /// looked up once.
    pub fn firstGame(self: *Welcome) ?Copy {
        if (self.first_game) |known| if (self.opened != null or !pathExists(self.io, known.path)) return known;
        if (self.locationText().len == 0) return null;
        const location = self.expand(self.locationText()) orelse return null;
        self.first_game = self.freeCopy(location, "My First Game");
        return self.first_game;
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
        if (self.fixed_folder) |folder| {
            if (self.classify(folder) != .empty) {
                self.failAt(.create, "{s} is no longer an empty folder: pick another one.", .{folder});
                return;
            }
        } else if (self.locationText().len == 0) {
            self.failAt(.location, "Choose a folder to create the project in.", .{});
            return;
        }
        const dir = self.plannedPath(self.arena.allocator()) orelse {
            self.failAt(.name, "That name and location do not make a usable folder.", .{});
            self.focus_name = true;
            return;
        };
        // A folder of that name with other things in it is never written
        // into: the template's files would land among them. A project there is
        // `AlreadyExists` below, with its own words.
        if (isDirectory(self.io, dir) and !isEmptyDirectory(self.io, dir) and !isProject(self.allocator, self.io, dir)) {
            self.failAt(.create, "{s} already has files in it: pick another name.", .{dir});
            return;
        }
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
        self.clearStatus();
    }

    /// Open the recent row at `index`. A folder that is gone says so under the
    /// list instead.
    pub fn openRecent(self: *Welcome, index: usize) void {
        if (index >= self.rows.len) return;
        const row = &self.rows[index];
        if (row.removed) return;
        row.found = self.probe(self.io, self.allocator, row.entry.path);
        switch (row.found) {
            .present => {
                self.opened = row.entry.path;
                self.clearStatus();
            },
            .missing => self.failAt(.recent, "No such folder: {s}. Locate… finds it where it moved to.", .{row.entry.path}),
            .not_project => self.failAt(.recent, "{s} no longer holds a {s}.", .{ row.entry.path, manifest_mod.file_name }),
        }
    }

    /// How many projects that can be opened the search leaves.
    pub fn foundCount(self: *const Welcome) usize {
        var count: usize = 0;
        for (self.rows, 0..) |row, index| count += @intFromBool(row.found == .present and self.rowShown(index));
        return count;
    }

    /// Where row `index` is among them; null when it is not one.
    pub fn foundPlace(self: *const Welcome, index: usize) ?usize {
        if (index >= self.rows.len or self.rows[index].found != .present or !self.rowShown(index)) return null;
        var place: usize = 0;
        for (self.rows[0..index], 0..) |row, before| place += @intFromBool(row.found == .present and self.rowShown(before));
        return place;
    }

    /// Open the one at `place` (Enter in the search field).
    pub fn openFound(self: *Welcome, place: usize) void {
        for (0..self.rows.len) |index| {
            if (self.foundPlace(index) == place) return self.openRecent(index);
        }
    }

    /// **Forget the recent row at `index`.** The file is written at once; the
    /// folder is never touched.
    pub fn removeRecent(self: *Welcome, index: usize) void {
        if (index >= self.rows.len or self.rows[index].removed) return;
        self.rows[index].removed = true;
        const path = self.rows[index].entry.path;
        _ = self.recent.remove(path);
        self.saveRecent(&.{.{ .path = path }});
    }

    /// Forget every row that can't be found ("Remove all").
    pub fn removeGone(self: *Welcome) void {
        var gone: std.ArrayList(recent.Change) = .empty;
        for (self.rows) |*row| {
            if (row.removed or row.found == .present) continue;
            row.removed = true;
            _ = self.recent.remove(row.entry.path);
            gone.append(self.arena.allocator(), .{ .path = row.entry.path }) catch continue;
        }
        self.show_gone = false;
        self.saveRecent(gone.items);
    }

    /// Show or fold the rows that can't be found.
    pub fn toggleGone(self: *Welcome) void {
        self.show_gone = !self.show_gone;
    }

    /// **Ask the system's folder picker** for `purpose`. One at a time; the
    /// answer comes back through `answer` (from the picker's thread, by way of
    /// `pollPick`, or straight from a test).
    pub fn pick(self: *Welcome, purpose: Purpose) void {
        if (self.asking != null) return;
        const start = self.pickStart(purpose);
        self.asking = purpose;
        if (self.desktop) |desktop| {
            desktop.pickFolder(desktop.context, .{ .purpose = purpose, .start = start });
            return;
        }
        // No picker on this platform: the typed path takes over.
        if (!has_folder_dialog) return self.answer(.failed);
        // A test build never shows a real dialog: with no `Recorder` the
        // question simply stays open.
        if (builtin.is_test) return;
        const context = self.frame_ctx orelse {
            self.asking = null;
            return;
        };
        const start_z: ?[:0]const u8 = if (start) |path| self.arena.allocator().dupeSentinel(u8, path, 0) catch null else null;
        Picked.clear();
        sdl3.dialog.showOpenFolder(void, folderPicked, null, context.window.handle, start_z, false);
    }

    /// The picker answered the open question.
    pub fn answer(self: *Welcome, result: Answer) void {
        const purpose = self.asking orelse return;
        self.asking = null;
        switch (result) {
            .cancelled => {},
            .failed => switch (purpose) {
                .open => {
                    self.show_path_field = true;
                    self.failAt(.open, "The system's folder picker did not open. Type the folder's path below.", .{});
                },
                .location => self.failAt(.location, "The system's folder picker did not open. Type the location instead.", .{}),
                .locate => self.failAt(.recent, "The system's folder picker did not open.", .{}),
            },
            .picked => |raw| {
                // Without a trailing separator, except on a root ("/", "C:\").
                const bare = std.mem.trimEnd(u8, raw, "/\\");
                const root = bare.len == 0 or bare[bare.len - 1] == ':';
                const path = self.own(if (root) raw[0..@min(raw.len, bare.len + 1)] else bare);
                switch (purpose) {
                    .open => {
                        setBuffer(&self.open_buffer, path);
                        self.openPath(path);
                    },
                    .location => {
                        self.fixed_folder = null;
                        setBuffer(&self.location_buffer, path);
                    },
                    .locate => |index| self.relocate(index, path),
                }
            },
        }
    }

    /// **Found again**: the recent row at `index` points at `path`, the folder
    /// the project moved to, if that folder is a project.
    fn relocate(self: *Welcome, index: usize, path: []const u8) void {
        if (index >= self.rows.len) return;
        const row = &self.rows[index];
        const name = if (row.entry.name.len > 0) row.entry.name else std.fs.path.basename(row.entry.path);
        if (!isProject(self.allocator, self.io, path)) {
            self.failAt(.recent, "{s} has no {s}: pick the folder {s} moved to.", .{ path, manifest_mod.file_name, name });
            return;
        }
        const moved_from = row.entry.path;
        _ = self.recent.relocate(moved_from, path) catch |err| {
            self.failAt(.recent, "The recent list could not be changed: {s}", .{@errorName(err)});
            return;
        };
        for (self.rows, 0..) |*other, other_index| {
            if (other_index != index and !other.removed and recent.samePath(other.entry.path, path)) other.removed = true;
        }
        row.entry.path = path;
        row.found = .present;
        row.removed = false;
        row.appear = true;
        self.saveRecent(&.{.{ .path = moved_from, .to = path }});
        self.noteAt(.recent, "{s} is listed at {s} now.", .{ name, path });
    }

    /// Open the docs in the person's browser.
    pub fn openDocs(self: *Welcome) void {
        if (self.desktop) |desktop| return desktop.openPage(desktop.context, docs_url);
        if (builtin.is_test) return;
        if (!dvui.openURL(.{ .url = docs_url })) self.failAt(.top, "The browser did not open. The docs are at {s}", .{docs_url});
    }

    /// Where a pick starts: the Location typed, the folder above a moved
    /// project's old place when that still exists.
    fn pickStart(self: *Welcome, purpose: Purpose) ?[]const u8 {
        switch (purpose) {
            .open => return null,
            .location => {
                const location = self.expand(self.locationText()) orelse return null;
                return if (isDirectory(self.io, location)) location else null;
            },
            .locate => |index| {
                if (index >= self.rows.len) return null;
                var parent = std.fs.path.dirname(self.rows[index].entry.path);
                while (parent) |folder| : (parent = std.fs.path.dirname(folder)) {
                    if (isDirectory(self.io, folder)) return folder;
                }
                return null;
            },
        }
    }

    /// **What a folder is**, for "Open folder…": a project, a folder inside
    /// one, an empty folder, another folder, a file, or nothing.
    pub fn classify(self: *Welcome, path: []const u8) FolderKind {
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return .missing;
        if (stat.kind != .directory) return .file;
        if (isProject(self.allocator, self.io, path)) return .project;
        var parent = std.fs.path.dirname(path);
        var steps: usize = 0;
        while (parent) |folder| : (parent = std.fs.path.dirname(folder)) {
            steps += 1;
            if (steps > max_parent_steps) break;
            if (isProject(self.allocator, self.io, folder)) return .{ .inside = self.own(folder) };
        }
        return if (isEmptyDirectory(self.io, path)) .empty else .other;
    }

    /// The name in the manifest at `root`, else the folder's name.
    fn projectName(self: *Welcome, root: []const u8) []const u8 {
        const arena = self.arena.allocator();
        const fallback = std.fs.path.basename(root);
        const path = std.fs.path.join(arena, &.{ root, manifest_mod.file_name }) catch return fallback;
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(256 * 1024)) catch return fallback;
        defer self.allocator.free(bytes);
        var parsed = manifest_mod.parse(self.allocator, bytes) catch return fallback;
        defer parsed.deinit();
        if (parsed.value.name.len == 0) return fallback;
        return self.own(parsed.value.name);
    }

    /// Make the changes just made to `recent` in its file too. A failure is said
    /// under the list; the list on screen keeps the change either way.
    fn saveRecent(self: *Welcome, changes: []const recent.Change) void {
        const path = self.recent_path orelse return;
        recent.change(self.allocator, self.io, path, changes) catch |err| {
            self.failAt(.recent, "The recent list could not be saved: {s}", .{@errorName(err)});
        };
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
            self.failAt(.examples, "Choose the folder to copy the example into: the Location on the New project page.", .{});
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
        self.clearStatus();
    }

    /// Where a copy goes, and what it is called.
    pub const Copy = struct {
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
    /// fails; the pages' own refusals are said beside them (`failAt`).
    pub fn fail(self: *Welcome, comptime format: []const u8, args: anytype) void {
        self.failAt(.top, format, args);
    }

    /// Report a failure **where it belongs** (`Place`). The frame that first
    /// draws it scrolls it into view, so the words are on screen whichever
    /// button or key raised them.
    pub fn failAt(self: *Welcome, place: Place, comptime format: []const u8, args: anytype) void {
        log.warn(format, args);
        self.say(place, true, format, args);
    }

    /// Tell the user something that is not a failure, where it belongs.
    pub fn noteAt(self: *Welcome, place: Place, comptime format: []const u8, args: anytype) void {
        log.info(format, args);
        self.say(place, false, format, args);
    }

    fn say(self: *Welcome, place: Place, is_error: bool, comptime format: []const u8, args: anytype) void {
        const text = std.fmt.allocPrint(self.arena.allocator(), format, args) catch "Something went wrong.";
        self.status = .{ .text = text, .is_error = is_error, .place = place };
        self.offer = null;
        self.status_unseen = true;
    }

    fn clearStatus(self: *Welcome) void {
        self.status = null;
        self.offer = null;
    }

    /// `~` / `~/x` expanded to the user's home; anything else copied. Owned by
    /// the sheet's arena.
    fn expand(self: *Welcome, path: []const u8) ?[]const u8 {
        return self.expandWith(self.arena.allocator(), path);
    }

    /// `expand` into `arena`, which the caller owns (a frame's hint must not grow
    /// the sheet's arena every frame). The home folder is the one `init` took
    /// (`Options.home`), so a frame reads no environment.
    fn expandWith(self: *Welcome, arena: Allocator, path: []const u8) ?[]u8 {
        if (path.len > 0 and path[0] == '~' and (path.len == 1 or path[1] == '/' or path[1] == '\\')) {
            const home = self.home_dir;
            if (home.len == 0) return arena.dupe(u8, path) catch null;
            const rest = std.mem.trimStart(u8, path[1..], "/\\");
            if (rest.len == 0) return arena.dupe(u8, home) catch null;
            return std.fs.path.join(arena, &.{ home, rest }) catch null;
        }
        return arena.dupe(u8, path) catch null;
    }

    pub fn own(self: *Welcome, text: []const u8) []const u8 {
        return self.arena.allocator().dupe(u8, text) catch "";
    }

    // ─── Motion ──────────────────────────────────────────────────────────────

    /// Whether every transition is instant: the editor's Reduced motion
    /// (`ds.motion.reduced`).
    pub fn instant(_: *const Welcome) bool {
        return ds.motion.reduced();
    }

    /// `target`, eased toward over `duration` with the design system's curve
    /// (`ds.motion`), or `target` itself when motion is reduced (`ds.anim`
    /// does that, and keeps its state in step for when motion comes back).
    /// Called every frame with the same `id` and `key`, so the eased value has
    /// a history.
    pub fn ease(_: *const Welcome, id: dvui.Id, key: []const u8, target: f32, duration: i32) f32 {
        return ds.anim.float(id, key, target, .{ .duration = duration, .easing = ds.motion.default });
    }

    /// A colour eased toward `target` (hover, selection).
    pub fn easeColor(_: *const Welcome, id: dvui.Id, key: []const u8, target: dvui.Color) dvui.Color {
        return ds.anim.color(id, key, target, .{ .duration = ds.motion.fast, .easing = ds.motion.default });
    }

    /// Start an appearance (0 → 1 over `ds.motion.normal`) for `id`.
    pub fn startEnter(self: *const Welcome, id: dvui.Id) void {
        if (self.instant()) return;
        dvui.animation(id, "_zg_enter", .{
            .start_val = 0,
            .end_val = 1,
            .end_time = ds.motion.normal,
            .easing = ds.motion.default,
        });
    }

    /// How far the appearance `startEnter` began has come: 1 when none runs.
    pub fn entered(id: dvui.Id) f32 {
        const animation = dvui.animationGet(id, "_zg_enter") orelse return 1;
        dvui.refresh(null, @src(), id);
        return std.math.clamp(animation.value(), 0, 1);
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
        self.frame_ctx = ctx;
        defer self.frame_ctx = null;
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
        if (chrome or self.title_bar) title_bar.draw(ctx, "Welcome", &.{});
        self.settings.takeKeys(self.allocator);
        if (title_bar.takeSettingsPress()) self.settings.toggle(self.allocator);

        // Esc goes back to the first page, taken before any widget draws
        // because a focused field would eat it. Tab is never taken.
        // Settings has it first while it is up. On the first page it forgets the
        // words of the search.
        const searched = self.search_buffer[0] != 0;
        if (!self.settings.isOpen() and (self.page != .home or self.engine != null or searched)) {
            for (dvui.events()) |*event| {
                if (event.handled or event.evt != .key) continue;
                const key = event.evt.key;
                if (key.action != .down or key.code != .escape) continue;
                event.handled = true;
                if (self.engine) |*card| {
                    if (card.back() != .back) continue;
                    card.deinit();
                    self.engine = null;
                    self.page_changed = true;
                } else if (self.page != .home) {
                    self.goTo(.home);
                } else {
                    self.search_buffer = @splat(0);
                    self.search_at = null;
                }
            }
        }

        const below = dvui.windowRectScale().rectFromPhysical(root.data().contentRectScale().r);
        const bar = if (chrome or self.title_bar) title_bar.declared.drag.h else 0;
        const settings_frame = self.settings.begin(.{ .x = below.x, .y = below.y + bar, .w = below.w, .h = @max(0, below.h - bar) }, self.look());
        const viewport = dvui.parentGet().data().contentRect();
        // A short window keeps more of itself for the list.
        const outer_padding = layout.snap(if (viewport.h < tagline_min_height) theme.space_lg else theme.space_xl);

        var scroll = ds.scrollArea(@src()).expand(.both).draw();
        {
            // ⚠ **The column is CENTRED BY A SNAPPED MARGIN, not by gravity.**
            // dvui's `gravity_x = 0.5` puts half the leftover width on the left,
            // and half of an odd remainder is half a logical pixel — 0.875 of a
            // physical one at 175 %. Every edge inside the column inherits it,
            // which was eleven `snapped` findings from one number (2026-09-06).
            // Rounding the margin UP and giving the column what is left keeps
            // the left edge exact and the column at most a pixel narrower.
            //
            // **A page's list or gallery takes the height the rest leaves**
            // and scrolls inside its own box (`roomFor`), so the actions above
            // never scroll away. Only when even the smallest list does not fit
            // does the whole sheet scroll. The column asks for no height of
            // its own: its measure is what the rest needs.
            const area = scroll.sa.data().contentRect();
            const wanted = @min(page_max_width + 2 * outer_padding, @max(320, area.w));
            const side_margin = layout.snapUp(@max(0, (area.w - wanted) / 2));
            const column_width = @max(0, area.w - 2 * side_margin - 2 * outer_padding);
            var page = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_md }, .{
                .min_size_content = .{ .w = column_width, .h = 0 },
                .max_size_content = .{ .w = column_width, .h = dvui.max_float_safe },
                .padding = dvui.Rect.all(outer_padding),
                .margin = .{ .x = side_margin, .w = side_margin },
                .expand = .vertical,
            });
            defer page.deinit();
            self.page_id = page.data().id;
            self.sheet_height = area.h;

            self.drawHeader(area.h >= tagline_min_height);
            if (self.engine) |*card| self.drawEngine(card) else self.drawPages(column_width);
        }
        scroll.deinit();
        self.settings.end(settings_frame, self.allocator, self.io);
        self.pollPick();
    }

    /// What the screen shows, in one number: the blur behind Settings is
    /// captured again when it changes.
    fn look(self: *const Welcome) u64 {
        const theme = ds.tokens.current;
        var hash = std.hash.Wyhash.init(@backingInt(self.page));
        hash.update(std.mem.asBytes(&theme.surface_0));
        hash.update(std.mem.asBytes(&theme.text_primary));
        hash.update(self.notice orelse "");
        hash.update(if (self.status) |status| status.text else "");
        hash.update(&.{ @intFromBool(self.engine != null), @intFromBool(self.show_gone), @intFromBool(self.show_path_field) });
        return hash.final();
    }

    /// The actions, then the page they chose.
    fn drawPages(self: *Welcome, column_width: f32) void {
        const theme = ds.tokens.current;
        self.drawActions(column_width);
        if (self.notice) |text| _ = drawBanner(text, false, null);
        self.drawStatusAt(.top);
        if (self.show_path_field) {
            // The field and what is said about it: one section, not a
            // row of a form with the actions above (`ui_lint` column).
            var section = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{ .expand = .horizontal });
            defer section.deinit();
            self.drawPathField();
            self.drawStatusAt(.open);
        } else self.drawStatusAt(.open);

        // The page fades in when it changes.
        const page_id = dvui.parentGet().extendId(@src(), @backingInt(self.page));
        if (self.page_changed) {
            self.page_changed = false;
            self.startEnter(page_id);
        }
        const alpha_before = dvui.alpha(entered(page_id));
        defer dvui.alphaSet(alpha_before);
        switch (self.page) {
            .home => if (self.isFirst()) welcome_pages.drawFirst(self) else welcome_recent.drawRecentCard(self),
            .new_project => welcome_pages.drawNewProject(self, column_width),
            .examples => welcome_pages.drawExamples(self),
        }
    }

    /// **The height a box that scrolls on its own may take** (the recent list,
    /// a gallery): the sheet's height less everything else the page drew, as
    /// the last frame measured it. A scroll area asks its parent for all of
    /// its content, so `expand` alone would grow the page instead. The page's
    /// measure less the box's own is the rest, which does not depend on what
    /// this answers, so it settles on the second frame and stays. A box the
    /// last frame did not draw counts as nothing (dvui keeps a measure only
    /// for a frame that drew it). Zero before the page is measured; the caller
    /// keeps its own floor.
    pub fn roomFor(self: *const Welcome, holder_id: dvui.Id) f32 {
        const page = dvui.minSizeGet(self.page_id) orelse return 0;
        const holder: f32 = if (dvui.minSizeGet(holder_id)) |size| size.h else 0;
        return layout.snapDown(@max(0, self.sheet_height - (page.h - holder)));
    }

    /// The status, if it belongs at `place`: a banner, with the offer's button
    /// when there is one. On the first frame it is drawn it fades in and is
    /// scrolled into view (dvui's `scrollTo` brings a rect inside the nearest
    /// scroll area).
    pub fn drawStatusAt(self: *Welcome, place: Place) void {
        const status = self.status orelse return;
        if (status.place != place) return;
        const id = dvui.parentGet().extendId(@src(), @backingInt(place));
        if (self.status_unseen) self.startEnter(id);
        const alpha_before = dvui.alpha(entered(id));
        defer dvui.alphaSet(alpha_before);
        const shown = drawBanner(status.text, status.is_error, if (self.offer) |offer| offer.label() else null);
        if (self.status_unseen) {
            self.status_unseen = false;
            dvui.scrollTo(.{ .screen_rect = shown.rect });
        }
        if (shown.acted) self.acceptOffer();
    }

    fn drawHeader(self: *Welcome, tagline: bool) void {
        const theme = ds.tokens.current;
        var header = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer header.deinit();
        {
            // ⚠ **The wordmark row states its own height, and the dot and the
            // version are centred by a SNAPPED MARGIN.** `gravity_y = 0.5` on a
            // 21-physical dot split a 54.6 px remainder in half — so the dot sat
            // on a fraction, and the whole sheet under the header inherited the
            // row's fractional height. Stating the height and rounding the inset
            // DOWN puts both on the grid (`title_bar.zig` centres its pills the
            // same way).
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
            });
            // The version, the way a person asks for help with it.
            const version_font = ds.font(theme.font_size_md);
            dvui.labelNoFmt(@src(), self.shown_version, .{}, .{
                .font = version_font,
                .color_text = .{ .color = theme.text_muted },
                .padding = dvui.Rect.all(0),
                .margin = .{ .y = layout.snapDown(@max(0, (row_height - version_font.textHeight()) / 2)) },
            });
        }
        if (tagline) wrapped(@src(), 0, "An AI-first game engine: describe your game in the chat and watch it appear.", ds.font(theme.font_size_md), theme.text_secondary);
    }

    /// **The actions**, on every page: New project and Open folder… first,
    /// both filled — the two ways in — then Examples and what zigame can do, and
    /// the docs at the end. A narrow window leaves out the icons, and in the
    /// narrowest the docs are an icon alone.
    fn drawActions(self: *Welcome, column_width: f32) void {
        const theme = ds.tokens.current;
        const icons = column_width >= icons_from;
        // One filled button a page: on the first one that is the first game's.
        const ways_in: ds.Variant = if (self.page == .home and self.isFirst()) .outlined else .filled;
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer row.deinit();
        if (action(@src(), "New project", "plus", ds.icons.plus, icons).variant(ways_in).tag(tags.new_project).draw()) {
            self.goTo(.new_project);
        }
        if (action(@src(), "Open folder…", "folder-open", ds.icons.folder_open, icons).variant(ways_in).disabled(self.asking != null).tag(tags.open_folder).draw()) {
            self.pick(.open);
        }
        if (action(@src(), "Examples", "gamepad", ds.icons.gamepad_2, icons).variant(.outlined).tag(tags.examples).draw()) {
            self.goTo(.examples);
        }
        if (action(@src(), "What zigame can do", "compass", ds.icons.compass, icons).variant(.outlined).tag(tags.features).draw()) {
            self.settings.showFeatures();
        }
        ds.spacer(@src());
        const reads = if (column_width >= docs_words_from)
            action(@src(), "Documentation", "book-open", ds.icons.book_open, icons).variant(.ghost).tag(tags.docs).draw()
        else docs: {
            const wrap = dvui.box(@src(), .{}, .{ .gravity_y = 0.5 });
            const wrap_rect = wrap.data().rectScale().r;
            const pressed = ds.iconButton(@src(), "book-open", ds.icons.book_open).variant(.ghost).size(.md).tag(tags.docs).draw();
            wrap.deinit();
            ds.tooltip(@src(), wrap_rect).text("Documentation").draw();
            break :docs pressed;
        };
        if (reads) self.openDocs();
    }

    /// The widths from which the actions keep their icons, and the docs their word.
    const icons_from: f32 = 776;
    const docs_words_from: f32 = 648;

    /// One of the actions, its icon in front where there is room for icons.
    fn action(src: std.builtin.SourceLocation, words: []const u8, comptime name: [:0]const u8, svg: []const u8, with_icon: bool) layout.Button {
        const plain = ds.button(src, words).size(.md);
        return if (with_icon) plain.icon(name, svg).iconFirst() else plain;
    }

    /// The typed-path field: shown when a path came from the command line or
    /// the system's folder picker is not there.
    fn drawPathField(self: *Welcome) void {
        const theme = ds.tokens.current;
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal, .tag = tags.path_field });
        defer row.deinit();
        const field = textField(@src(), 3, &self.open_buffer, host_look.examplePath());
        if (ds.button(@src(), "Open").variant(.outlined).size(.md).gravityY(0.5).draw() or field.enter_pressed) self.openPath(self.openText());
    }

    // ─── The native folder picker ────────────────────────────────────────────

    /// SDL answers on its own thread, so the pick lands in this guarded slot and
    /// `pollPick` hands it to `answer` on the next frame. The lock is a
    /// spinlock for the same reason `ops/log_buffer.zig` uses one: SDL's
    /// callback thread has no `std.Io` to hand a `std.Io.Mutex`, and the
    /// critical section is one uncontended `memcpy` of a path.
    const Picked = struct {
        const Kind = enum { none, picked, cancelled, failed };
        var locked: std.atomic.Value(bool) = .init(false);
        var buffer: [path_capacity]u8 = undefined;
        var len: usize = 0;
        var kind: Kind = .none;

        fn lock() void {
            while (locked.swap(true, .acquire)) std.atomic.spinLoopHint();
        }

        fn unlock() void {
            locked.store(false, .release);
        }

        fn clear() void {
            lock();
            defer unlock();
            kind = .none;
        }

        fn deliver(answer_kind: Kind, path: []const u8) void {
            lock();
            defer unlock();
            const count = @min(path.len, buffer.len - 1);
            @memcpy(buffer[0..count], path[0..count]);
            len = count;
            kind = answer_kind;
        }

        fn take(out: []u8) ?Answer {
            lock();
            defer unlock();
            const taken = kind;
            kind = .none;
            return switch (taken) {
                .none => null,
                .cancelled => .cancelled,
                .failed => .failed,
                .picked => blk: {
                    const count = @min(len, out.len);
                    @memcpy(out[0..count], buffer[0..count]);
                    break :blk .{ .picked = out[0..count] };
                },
            };
        }
    };

    fn folderPicked(_: ?*void, file_list: ?[]const [*:0]const u8, _: ?usize, err: bool) void {
        if (err) return Picked.deliver(.failed, "");
        const list = file_list orelse return Picked.deliver(.failed, "");
        if (list.len == 0) return Picked.deliver(.cancelled, "");
        Picked.deliver(.picked, std.mem.span(list[0]));
    }

    fn pollPick(self: *Welcome) void {
        if (self.asking == null or self.desktop != null) return;
        var buffer: [path_capacity]u8 = undefined;
        const result = Picked.take(&buffer) orelse return;
        self.answer(result);
    }
};

// ─── Small shared pieces ─────────────────────────────────────────────────────

/// The file system's answer for a remembered folder.
pub fn probeFolder(io: std.Io, allocator: Allocator, path: []const u8) Found {
    if (!isDirectory(io, path)) return .missing;
    return if (isProject(allocator, io, path)) .present else .not_project;
}

/// A row's stable identity: its path when the sheet opened.
pub fn rowKey(path: []const u8) u64 {
    return std.hash.Wyhash.hash(0x77656c63, path);
}

/// The id a recent row's motion and hover are kept under.
pub fn rowId(key: u64) dvui.Id {
    return @fromBackingInt(@intCast(key));
}

/// Whether the thing kept under `key` was hovered on the previous frame (a
/// fill is painted before this frame's hover is known).
pub fn hoveredLast(key: dvui.Id) bool {
    return dvui.dataGetPtrDefault(null, key, "_zg_hover", bool, false).*;
}

pub fn setHovered(key: dvui.Id, hovered: bool) void {
    dvui.dataGetPtrDefault(null, key, "_zg_hover", bool, false).* = hovered;
}

/// Text that wraps at the column's width instead of being clipped — every
/// sentence here is written by a template author or by the file system, so none
/// of them can be assumed to fit.
pub fn wrapped(src: std.builtin.SourceLocation, key: usize, text: []const u8, font: dvui.Font, color: dvui.Color) void {
    // ⚠ **The block rounds its OWN height.** A paragraph is n x a font's line
    // box, the line box is fractional (14.30, 15.60, 16.90 logical px in this
    // face), and everything laid out under it then starts on a fraction that no
    // amount of snapping the thing below can undo. `ds.snapHeightBox` pins the
    // height to what the block measured last frame, rounded.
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
pub fn sectionTitle(key: usize, text: []const u8) void {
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
pub fn fieldLabel(key: usize, text: []const u8) void {
    const theme = ds.tokens.current;
    var block = ds.snapHeightBox(@src(), key);
    defer block.deinit();
    dvui.labelNoFmt(@src(), text, .{}, .{
        .font = ds.fontMedium(theme.font_size_md),
        .color_text = .{ .color = theme.text_secondary },
        .id_extra = key,
    });
}

/// What a banner reported this frame.
pub const BannerResult = struct {
    /// Physical, what `dvui.scrollTo` takes.
    rect: dvui.Rect.Physical,
    /// Its action button was pressed.
    acted: bool = false,
};

/// A note (`is_error` paints it in the destructive colour), with one action
/// button under the words when `action` names one.
///
/// A banner is a PANEL, so its tint is `statusWash` and its ink
/// `onStatusSoft` of the same base (dvui-ds `8fa44bc`): at a low alpha over a
/// near-black surface every hue composites to the same murky slate, so the
/// error banner and the note banner were nearly the same colour.
pub fn drawBanner(text: []const u8, is_error: bool, action: ?[]const u8) BannerResult {
    const theme = ds.tokens.current;
    const tint = if (is_error) theme.destructive else theme.accent;
    var banner = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{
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
    var acted = false;
    if (action) |words| acted = ds.button(@src(), words).variant(.outlined).size(.sm).tag(tags.offer).draw();
    return .{ .rect = banner.data().rectScale().r, .acted = acted };
}

/// What a text field reported this frame.
pub const FieldResult = struct {
    enter_pressed: bool,
    focused: bool,
    /// The entry's widget id (what `dvui.focusWidget` takes).
    id: dvui.Id,
};

/// One of the sheet's text fields — **the design system's `textInput`, straight**.
///
/// It used to be a hand-rolled `dvui.TextEntryWidget`, because the DS builder
/// only drew and this sheet needs the Enter key. That bypass is what let the
/// two halves drift (dvui-ds `0c43a12`). `draw()` reports Enter, focus and the
/// entry's own id now, so there is one door (dvui-ds `9c6267e`).
pub fn textField(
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
    // layout is part of them.
    const shown = if (trimmed(buffer).len > 0) trimmed(buffer) else placeholder;
    const options = ds.textInput(src, buffer).size(.md).inputOpts(ds.tokens.current.border_input);
    const box = options.fontGet().textSize(shown);
    const pad = options.paddingGet();
    ui_dump.noteTextBox(field.id.asU64(), shown, box.w + pad.x + pad.w, box.h + pad.y + pad.h);

    return .{ .enter_pressed = field.enter_pressed, .focused = field.focused, .id = field.id };
}

/// Overwrite a NUL-terminated field buffer with `text` (clipped to fit).
pub fn setBuffer(buffer: []u8, text: []const u8) void {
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

/// `path` is a folder with nothing in it.
pub fn isEmptyDirectory(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var walker = dir.iterate();
    const first = walker.next(io) catch return false;
    return first == null;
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

/// Narrowest a template card's content may be (`welcome_pages.zig`, the page
/// that draws the gallery).
pub const min_card_content_width = welcome_pages.min_card_content_width;
/// How many template cards fit one row (`welcome_pages.templatesPerRow`).
pub const templatesPerRow = welcome_pages.templatesPerRow;
/// The content width each card of a row gets (`welcome_pages.templateCardWidth`).
pub const templateCardWidth = welcome_pages.templateCardWidth;

test {
    _ = welcome_settings;
    _ = @import("welcome_tests.zig");
    _ = @import("welcome_fit_tests.zig");
    _ = @import("welcome_first_tests.zig");
    _ = @import("recent_tests.zig");
    // The card is otherwise reached only through `game.zig`, which a filtered
    // run may never compile: named here, `-Dtest-filter=engine_card` runs it.
    _ = @import("engine_card.zig");
}
