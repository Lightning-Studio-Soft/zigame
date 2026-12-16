//! `zigame-launch.json` — the file that turns the engine binary into a game.
//!
//! ```json
//! {
//!   "zigame_launch": 1,
//!   "project": "game",
//!   "title": "Sandbox",
//!   "width": 1280,
//!   "height": 720,
//!   "fullscreen": false,
//!   "version": "1.2.0",
//!   "engine": "1.0.0",
//!   "update": { "url": "https://…/latest.json", "public_key": "…" }
//! }
//! ```
//!
//! `zigame build` writes one next to the copied executable; the executable
//! looks for it next to itself at startup (`findNextToExe`) and, when it is
//! there and no command was given, plays `project` instead of opening the
//! editor (docs/PACKAGING.md → "The launcher rule"). `project` is relative to
//! the launch file's directory (absolute is accepted too), so the bundle can be
//! moved anywhere and started from any working directory.
//!
//! **Two places are searched**, in order: the executable's own directory, then
//! its sibling `../Resources`. The second is what makes a macOS `.app` work —
//! `Contents/MacOS/` may hold nothing but the Mach-O binary or `codesign`
//! refuses the bundle, so the launch file and `game/` live in
//! `Contents/Resources/` (`mac_app.zig`). The rule is not
//! macOS-only: a folder called `Resources` beside the executable's folder is
//! rare enough everywhere, and one code path is one behaviour to test.
const std = @import("std");

/// File name, next to the executable.
pub const file_name = "zigame-launch.json";

/// Value of `zigame_launch`; a different one is not this format.
pub const format_version: u32 = 1;

/// The project folder inside a bundle.
pub const default_project_dir = "game";

/// The version a bundle carries when `project.json` names none. The updater
/// compares the manifest's version against this (`update.zig`), so an unversioned
/// bundle accepts the first version anyone publishes.
pub const default_version = @import("../project/metadata_settings.zig").default_version;

/// Window defaults when neither the launch file nor `project.json` says.
pub const default_width: u32 = 1280;
pub const default_height: u32 = 720;

/// Largest launch file `read` accepts (it is a handful of fields).
pub const max_bytes: usize = 64 * 1024;

/// What the packaged executable is told to run.
pub const Config = struct {
    /// Format marker. Not a caller's choice: `render` always writes
    /// `format_version`, and a file without it is not one of ours (which is how
    /// a stray `{}` is refused rather than read as "all defaults").
    zigame_launch: u32 = 0,
    /// The project folder, relative to the executable (or absolute).
    project: []const u8 = default_project_dir,
    /// Window caption; empty falls back to the project's own name.
    title: []const u8 = "",
    /// Window size in pixels.
    width: u32 = default_width,
    height: u32 = default_height,
    /// Start the window full screen at the desktop resolution.
    fullscreen: bool = false,
    /// Use vertical synchronization; older bundles retain the original default.
    vsync: bool = true,
    /// What this build is, for the updater's version comparison. Comes from
    /// `project.json`'s `version` (`bundle.zig`), `default_version` otherwise.
    version: []const u8 = default_version,
    /// The engine version that packaged this bundle (`version.zig`) —
    /// what a player's bug report needs and the executable cannot say once it
    /// has been renamed and stamped with the game's own version. Informational:
    /// nothing refuses a bundle over it. "" in a launch file written before the
    /// field existed.
    engine: []const u8 = "",
    /// Saved attribution and the icon path relative to project, for hosts and
    /// platform packagers. Older launch files keep the existing defaults.
    author: []const u8 = "",
    icon: []const u8 = "",
    /// Where to look for a newer version, and whose signature to trust. Absent
    /// — the default — means **this game never touches the network**
    /// (docs/PACKAGING.md → "Updates", `update.zig`).
    update: ?Update = null,

    /// The `update` object. `zigame build --update <base-url>` writes it.
    pub const Update = struct {
        /// Absolute URL of `latest.json`.
        url: []const u8 = "",
        /// Base64 Ed25519 public key the manifest must be signed with. Empty
        /// means NO UPDATER: nothing is fetched, ever (`update.check` refuses
        /// without a key — an unverified manifest is never believed).
        public_key: []const u8 = "",
    };
};

/// Encode a config as indented JSON with a trailing newline. Caller frees.
pub fn render(allocator: std.mem.Allocator, config: Config) error{OutOfMemory}![]u8 {
    var stamped = config;
    stamped.zigame_launch = format_version;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // `emit_null_optional_fields = false`: a bundle with no updater writes no
    // `update` key at all, which is what "no network by default" looks like on
    // disk.
    std.json.Stringify.value(stamped, .{
        .whitespace = .indent_2,
        .emit_null_optional_fields = false,
    }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub const ParseError = error{
    /// Not JSON, not an object of these fields, or the wrong `zigame_launch`.
    NotALaunchFile,
    OutOfMemory,
};

/// Parse a launch file. The returned `Parsed` owns every string. Unknown keys
/// are ignored (a newer engine may add fields); a zero width or height falls
/// back to the default rather than opening a window nobody can see.
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) ParseError!std.json.Parsed(Config) {
    var parsed = std.json.parseFromSlice(Config, allocator, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotALaunchFile,
    };
    errdefer parsed.deinit();
    if (parsed.value.zigame_launch != format_version) return error.NotALaunchFile;
    if (parsed.value.project.len == 0) return error.NotALaunchFile;
    if (parsed.value.width == 0) parsed.value.width = default_width;
    if (parsed.value.height == 0) parsed.value.height = default_height;
    return parsed;
}

/// A launch file found on disk, with its paths resolved.
pub const Found = struct {
    parsed: std.json.Parsed(Config),
    /// Absolute path of the directory the file (and the executable) sits in.
    dir: []u8,
    /// Absolute path of the project to play.
    project_dir: []u8,

    /// What the file said.
    pub fn config(self: *const Found) *const Config {
        return &self.parsed.value;
    }

    pub fn deinit(self: *Found, allocator: std.mem.Allocator) void {
        self.parsed.deinit();
        allocator.free(self.dir);
        allocator.free(self.project_dir);
        self.* = undefined;
    }
};

pub const FindError = ParseError || error{
    /// The directory could not be read (permissions, a deleted executable).
    ReadFailed,
    /// The OS does not let a process learn its own path.
    ExePathUnavailable,
};

/// The directory a `.app` keeps its resources in, one level up from the
/// executable's own `Contents/MacOS`.
pub const resources_dir_name = "Resources";

/// Look for a launch file next to the running executable. `null` means there is
/// none — the plain `zigame` binary, which then behaves as the CLI/editor. A
/// file that IS there but does not parse is an error, not a fallback: a broken
/// bundle must say so instead of silently opening the editor.
pub fn findNextToExe(allocator: std.mem.Allocator, io: std.Io) FindError!?Found {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = std.process.executableDirPath(io, &buffer) catch return error.ExePathUnavailable;
    return findNear(allocator, io, buffer[0..length]);
}

/// `findNextToExe` for an explicit executable directory (what the tests drive):
/// the directory itself first, then its sibling `../Resources` — the layout a
/// macOS `.app` has, where the executable sits in `Contents/MacOS` and the game
/// in `Contents/Resources` (`mac_app.zig`). A launch file present in the first
/// place wins, and one that is present but broken is still an error rather than
/// a reason to look in the second.
pub fn findNear(allocator: std.mem.Allocator, io: std.Io, exe_dir: []const u8) FindError!?Found {
    if (try findIn(allocator, io, exe_dir)) |found| return found;
    const parent = std.fs.path.dirname(exe_dir) orelse return null;
    const resources = std.fs.path.join(allocator, &.{ parent, resources_dir_name }) catch return error.OutOfMemory;
    defer allocator.free(resources);
    return findIn(allocator, io, resources);
}

/// `findNextToExe` for an explicit directory (what the tests drive).
pub fn findIn(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) FindError!?Found {
    const path = std.fs.path.join(allocator, &.{ dir, file_name }) catch return error.OutOfMemory;
    defer allocator.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => return null,
        else => return error.ReadFailed,
    };
    defer allocator.free(bytes);

    var parsed = try parse(allocator, bytes);
    errdefer parsed.deinit();
    const owned_dir = allocator.dupe(u8, dir) catch return error.OutOfMemory;
    errdefer allocator.free(owned_dir);
    const project_dir = resolveProject(allocator, dir, parsed.value.project) catch return error.OutOfMemory;
    return .{ .parsed = parsed, .dir = owned_dir, .project_dir = project_dir };
}

/// The project path a launch file names, made absolute against the executable's
/// directory. Caller frees.
pub fn resolveProject(allocator: std.mem.Allocator, dir: []const u8, project: []const u8) error{OutOfMemory}![]u8 {
    if (std.fs.path.isAbsolute(project)) return allocator.dupe(u8, project);
    return std.fs.path.join(allocator, &.{ dir, project });
}
