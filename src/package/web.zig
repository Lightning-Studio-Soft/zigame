//! **`zigame build --web` — a project becomes a page** (docs/PACKAGING.md → "Web").
//!
//! ```
//! <out>/<Name>-web/        the page, ready for any static host
//!   index.html             the canvas and the message line
//!   zigame.js              the page's runtime: WASI over an in-memory file system, the loop, input
//!   zigame-ui.js           paints the screens and the HUD over the canvas from `zigame_web_ui()`
//!   zigame-touch.js        the touch controls on a phone: a stick and the game's buttons as a pad
//!   zigame-audio.js        the AudioWorklet processor the game's sound plays through
//!   zigame-net.js          joins a match over the page's WebSocket (`?join=ws://<host>:<port>`)
//!   zigame-webgpu.js       the WebGPU bridge the engine's wgpu calls go through
//!   wgpu-layout.js         the bridge's struct offsets for wasm32
//!   fonts/*.ttf            the design system's faces the screens are painted with
//!   zigame.wasm            the game module: the engine built for wasm32-wasi
//!   game.tar               the project (`web_archive.zig`)
//!   THIRD_PARTY_NOTICES.md, zigame-LICENSE.txt   the licences (notices.zig)
//! <out>/<Name>-web.zip     the same folder zipped, index.html at its root — itch.io's HTML5 upload
//! ```
//!
//! There is no compilation step here either: the page files are embedded in this binary
//! (`web/page.zig`, the `web_page` module) and the module is the web build of the engine
//! (`zig build web` → `zig-out/web/zigame.wasm`), found by `findModule`. The rules, each with a
//! test: a project that fails `check` is refused (like every build); a file that is not the web
//! game module is refused with what it lacks (`checkModule`); a rebuild replaces its own folder
//! and never empties one that is not. A 3D-physics game builds like any other: the web game
//! module has Jolt in it (single-threaded; a module built with `-Dweb-jolt=false` refuses such a
//! game when it starts, and the page says so).
const std = @import("std");
const page = @import("web_page");
const web_archive = @import("web_archive.zig");
const bundle = @import("bundle.zig");
const launch_mod = @import("launch.zig");
const name_mod = @import("name.zig");
const publish_zip = @import("publish_zip.zig");
const project_mod = @import("../project/project.zig");
const validate = @import("../project/validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const native_mod = @import("../native/native.zig");
const runtimes = @import("runtimes.zig");
const notices = @import("notices.zig");
const api = @import("../ops/api.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.build);

/// One file of the page (`web/page.zig`).
pub const PageFile = page.File;

/// The page files this binary carries.
pub const page_files: []const PageFile = &page.files;

/// Where the page loads each of its faces from (`zigame-ui.js` `builtinFaces`).
pub const font_files: []const []const u8 = &page.font_files;

/// The faces every web build writes under `fonts/` unless `Options.fonts` names others: the
/// design system's, which the core layer cannot reach — the zigame binary hands them over at
/// start (`main.zig`). Empty in a test binary: the page then paints its text in the browser's
/// sans-serif, and the build says so.
var default_fonts: []const PageFile = &.{};

/// Set the faces `build` writes by default (the zigame binary, once, before any command).
pub fn setDefaultFonts(fonts: []const PageFile) void {
    default_fonts = fonts;
}

/// The faces `build` writes when `Options.fonts` is null.
pub fn defaultFonts() []const PageFile {
    return default_fonts;
}

/// The web folder is `<Name>` plus this, beside a folder bundle's `<Name>`.
pub const dir_suffix = "-web";
/// The zip beside it: `<Name>-web.zip`.
pub const zip_suffix = "-web.zip";
/// The module's name in the web folder (what `index.html` fetches).
pub const module_file = "zigame.wasm";
/// Names the module when neither `--wasm` nor a copy next to zigame does.
pub const module_env = "ZIGAME_WEB_WASM";
/// Largest module read (the engine's is a few MB; this only stops a wrong file).
pub const max_module_bytes: usize = 256 * 1024 * 1024;

/// What the page calls on the module: a file without all of these is not the web game module
/// (docs/WEB.md → "The ABI").
pub const required_exports = [_][]const u8{
    "memory",
    "zigame_web_version",
    "zigame_web_start",
    "zigame_web_frame",
    "zigame_web_key",
    "zigame_web_key_count",
    "zigame_web_key_code",
    "zigame_web_pointer",
    "zigame_web_gamepad",
    "zigame_web_resize",
    "zigame_web_digest",
    "zigame_web_frame_count",
};

/// What the WebGPU bridge needs from a module that draws (imports from `"wgpu"`).
pub const bridge_exports = [_][]const u8{ "__indirect_function_table", "zigame_wgpu_alloc", "zigame_wgpu_free", "zigame_wgpu_layout_hash" };

/// The import modules the page provides; anything else could never be satisfied.
pub const page_import_modules = [_][]const u8{ "wasi_snapshot_preview1", "wgpu" };

pub const Options = struct {
    allocator: Allocator,
    io: std.Io,
    /// The project (absolute or cwd-relative).
    project_dir: []const u8,
    /// Parent of the web folder; null means `<project>/dist`.
    out_dir: ?[]const u8 = null,
    /// Overrides the project's name for the folder and the zip (sanitised — `name.zig`).
    name: ?[]const u8 = null,
    /// The web game module to ship (`findModule`).
    module_path: []const u8,
    /// Also write the zip for itch.io's HTML5 upload.
    zip: bool = true,
    /// Where the zip goes; null is `<out>/<Name>-web.zip` (a release names it by version).
    zip_path: ?[]const u8 = null,
    /// The page; the embedded one unless a test hands in its own.
    page: []const PageFile = page_files,
    /// The faces written under `fonts/` (names like `fonts/Geist-Regular.ttf`); null is
    /// `defaultFonts()`.
    fonts: ?[]const PageFile = null,
    /// What the project's own Zig (`src/root.zig`) may do in this build.
    native: NativeCode = .build,
    /// The engine archive a native project is linked with; null is
    /// `libzigame-web.a` beside `module_path` (`archivePath`). The CLI and
    /// `/publish` name the one this engine pins when none is beside the module
    /// (`runtimes.ensureWebFile(.archive)`).
    archive_path: ?[]const u8 = null,
    /// Where the pinned Zig is looked for (every place, unless a test narrows it).
    compiler_search: native_mod.compiler.Search = .{},
};

/// A project's own Zig in a browser build (the rule (9), docs/WEB.md ->
/// "Native code"): `.build` compiles it for wasm32-wasi and links it into the
/// module with the engine archive; `.untrusted` refuses, as a desktop bundle does.
pub const NativeCode = bundle.NativeCode;

/// The refusal `NativeCode.untrusted` gives.
pub const untrusted_native_sentence = bundle.untrusted_native_sentence;

/// What the build produced. Every string is owned by `allocator`.
pub const Result = struct {
    allocator: Allocator,
    /// Absolute path of the web folder.
    root: []u8,
    /// The sanitised name.
    name: []u8,
    /// Absolute path of the zip; null when none was asked for.
    zip_path: ?[]u8 = null,
    zip_bytes: u64 = 0,
    module_bytes: u64,
    page_bytes: u64,
    /// Faces written under `fonts/` (0: the page paints text in the browser's sans-serif).
    fonts: usize = 0,
    /// `game.tar`: its files (the launch file included) and size.
    archive: web_archive.Result,
    /// Files and bytes in the web folder.
    total_files: usize,
    total_bytes: u64,
    /// The project's Zig is linked into the module (D30 (9)).
    native_linked: bool = false,
    /// …and the compiler ran for it (false: the same source and archive were
    /// linked before, `.zigame/native/web/`).
    native_compiled: bool = false,

    pub fn deinit(self: *Result) void {
        self.allocator.free(self.root);
        self.allocator.free(self.name);
        if (self.zip_path) |path| self.allocator.free(path);
        self.* = undefined;
    }
};

/// The failures this module names itself; the rest come from the file system and the zip.
pub const Error = error{
    /// `zigame check` reported errors — see the `bundle.Report`.
    ProjectInvalid,
    /// The name has no usable characters left (`--name` needed).
    EmptyName,
    /// The name is a reserved Windows device name.
    ReservedName,
    /// The web folder would contain the project it packages.
    OutputContainsProject,
    /// The web folder exists, holds files, and is not a previous web build.
    OutputNotEmpty,
    /// The module file is not the web game module (the log says what it lacks).
    NotAWebModule,
    /// `--wasm`, or `ZIGAME_WEB_WASM`, names a file that is not there.
    ModuleNotFound,
};

// ─── Finding the module ──────────────────────────────────────────────────────

/// Where to look for the web game module, first hit wins.
pub const Search = struct {
    /// `--wasm <path>`: must exist.
    explicit: ?[]const u8 = null,
    /// `ZIGAME_WEB_WASM`: must exist when set.
    env: ?[]const u8 = null,
    /// The running zigame: `<its folder>/../web/zigame.wasm` (an install prefix, `zig-out/`),
    /// `<its folder>/web/zigame.wasm` and `<its folder>/zigame.wasm`.
    exe_path: ?[]const u8 = null,
};

/// The module's path (owned), or null when nothing was named and none sits next to zigame.
pub fn findModule(allocator: Allocator, io: std.Io, search: Search) (Error || error{OutOfMemory})!?[]u8 {
    for ([_]?[]const u8{ search.explicit, search.env }) |named| {
        const path = named orelse continue;
        if (path.len == 0) continue;
        if (!isFile(io, path)) return Error.ModuleNotFound;
        return try allocator.dupe(u8, path);
    }
    const exe = search.exe_path orelse return null;
    const folder = std.fs.path.dirname(exe) orelse return null;
    // The prefix is taken by name, never as `<folder>/..`: Linux resolves `..` through the
    // folder itself (so the lookup fails when it is not there), Windows by the text.
    const prefix = std.fs.path.dirname(folder) orelse folder;
    const candidates = [_][]const []const u8{
        &.{ prefix, "web", module_file },
        &.{ folder, "web", module_file },
        &.{ folder, module_file },
    };
    for (candidates) |parts| {
        const path = try std.fs.path.join(allocator, parts);
        if (isFile(io, path)) return path;
        allocator.free(path);
    }
    return null;
}

fn isFile(io: std.Io, path: []const u8) bool {
    const stat = Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

// ─── Checking the module ─────────────────────────────────────────────────────

/// Why a file is not the web game module.
pub const ModuleProblem = union(enum) {
    /// Not a WebAssembly binary (or a damaged one).
    not_wasm,
    /// It does not export this, which the page calls.
    missing_export: []const u8,
    /// It imports from this module, which the page does not provide.
    foreign_import: []const u8,

    /// The sentence the log and the CLI print.
    pub fn describe(self: ModuleProblem, buffer: []u8) []const u8 {
        return switch (self) {
            .not_wasm => "it is not a WebAssembly module",
            .missing_export => |name| std.fmt.bufPrint(buffer, "it does not export {s}, which the page calls (is it the web build of the engine, `zig build web`?)", .{name}) catch "it lacks an export the page calls",
            .foreign_import => |name| std.fmt.bufPrint(buffer, "it imports from \"{s}\", which the page does not provide (only WASI and the WebGPU bridge)", .{name}) catch "it imports from a module the page does not provide",
        };
    }
};

/// Null when `bytes` is a module the page can run: WebAssembly, every `required_exports` name
/// (and `bridge_exports` when it imports from `"wgpu"`), and imports only from
/// `page_import_modules`. Names in a problem borrow `bytes`.
pub fn checkModule(bytes: []const u8) ?ModuleProblem {
    var reader = WasmReader{ .bytes = bytes };
    reader.expectHeader() catch return .not_wasm;
    var found: [required_exports.len + bridge_exports.len]bool = @splat(false);
    var draws = false;
    while (!reader.atEnd()) {
        const section = reader.section() catch return .not_wasm;
        var body = WasmReader{ .bytes = section.body };
        switch (section.id) {
            2 => {
                const count = body.count() catch return .not_wasm;
                for (0..count) |_| {
                    const module = body.name() catch return .not_wasm;
                    _ = body.name() catch return .not_wasm;
                    body.skipImportDescription() catch return .not_wasm;
                    if (std.mem.eql(u8, module, "wgpu")) draws = true;
                    if (!isPageModule(module)) return .{ .foreign_import = module };
                }
            },
            7 => {
                const count = body.count() catch return .not_wasm;
                for (0..count) |_| {
                    const name = body.name() catch return .not_wasm;
                    _ = body.byte() catch return .not_wasm;
                    _ = body.leb() catch return .not_wasm;
                    for (required_exports ++ bridge_exports, &found) |wanted, *seen| {
                        if (std.mem.eql(u8, name, wanted)) seen.* = true;
                    }
                }
            },
            else => {},
        }
    }
    for (required_exports, found[0..required_exports.len]) |name, seen| {
        if (!seen) return .{ .missing_export = name };
    }
    if (draws) {
        for (bridge_exports, found[required_exports.len..]) |name, seen| {
            if (!seen) return .{ .missing_export = name };
        }
    }
    return null;
}

fn isPageModule(module: []const u8) bool {
    for (page_import_modules) |provided| {
        if (std.mem.eql(u8, module, provided)) return true;
    }
    return false;
}

/// Just enough of the binary format to read a module's imports and exports.
const WasmReader = struct {
    bytes: []const u8,
    at: usize = 0,

    const Malformed = error{Malformed};

    fn atEnd(self: *const WasmReader) bool {
        return self.at >= self.bytes.len;
    }

    fn byte(self: *WasmReader) Malformed!u8 {
        if (self.at >= self.bytes.len) return error.Malformed;
        defer self.at += 1;
        return self.bytes[self.at];
    }

    fn take(self: *WasmReader, length: usize) Malformed![]const u8 {
        if (length > self.bytes.len - self.at) return error.Malformed;
        defer self.at += length;
        return self.bytes[self.at..][0..length];
    }

    /// An unsigned LEB128 of up to 64 bits.
    fn leb(self: *WasmReader) Malformed!u64 {
        var value: u64 = 0;
        var shift: u7 = 0;
        while (true) {
            const next = try self.byte();
            if (shift >= 64) return error.Malformed;
            value |= @as(u64, next & 0x7f) << @intCast(shift);
            if (next & 0x80 == 0) return value;
            shift += 7;
        }
    }

    /// A vector's length: a LEB128 that must fit this target's `usize` (32 bits on wasm32, where
    /// this also runs: the publish op reaches it inside the web build).
    fn count(self: *WasmReader) Malformed!usize {
        return std.math.cast(usize, try self.leb()) orelse error.Malformed;
    }

    fn name(self: *WasmReader) Malformed![]const u8 {
        const length = try self.leb();
        if (length > self.bytes.len) return error.Malformed;
        return self.take(@intCast(length));
    }

    fn expectHeader(self: *WasmReader) Malformed!void {
        const header = try self.take(8);
        if (!std.mem.eql(u8, header, "\x00asm\x01\x00\x00\x00")) return error.Malformed;
    }

    const Section = struct { id: u8, body: []const u8 };

    fn section(self: *WasmReader) Malformed!Section {
        const id = try self.byte();
        const length = try self.leb();
        if (length > self.bytes.len) return error.Malformed;
        return .{ .id = id, .body = try self.take(@intCast(length)) };
    }

    fn limits(self: *WasmReader) Malformed!void {
        const flags = try self.byte();
        _ = try self.leb();
        if (flags & 1 != 0) _ = try self.leb();
    }

    /// Past one import's description: a function, table, memory, global or tag.
    fn skipImportDescription(self: *WasmReader) Malformed!void {
        switch (try self.byte()) {
            0 => _ = try self.leb(),
            1 => {
                _ = try self.byte();
                try self.limits();
            },
            2 => try self.limits(),
            3 => _ = try self.take(2),
            4 => {
                _ = try self.byte();
                _ = try self.leb();
            },
            else => return error.Malformed,
        }
    }
};

// ─── The build ───────────────────────────────────────────────────────────────

/// Package `options.project_dir` for the browser. `report` (optional) receives the project's
/// diagnostics; free it with `bundle.Report.deinit`.
pub fn build(options: Options, report: ?*bundle.Report) !Result {
    const allocator = options.allocator;
    const io = options.io;

    var project = try project_mod.Project.open(allocator, options.project_dir);
    defer project.deinit();
    const has_native = native_mod.compiler.hasSource(io, project.root);
    if (has_native and options.native == .untrusted) {
        try refuse(allocator, report, untrusted_native_sentence);
        return Error.ProjectInvalid;
    }
    try checkProject(allocator, io, &project, has_native, report);
    const metadata = try project.manifest().metadataSettings();

    var name_buffer: [name_mod.max_len]u8 = undefined;
    const sanitised = name_mod.sanitize(&name_buffer, options.name orelse project.manifest().name);
    if (sanitised.len == 0) return Error.EmptyName;
    if (name_mod.isReserved(sanitised)) return Error.ReservedName;

    // The module is read and checked BEFORE anything is written: a wrong file never replaces
    // a working web build.
    const engine_module = Dir.cwd().readFileAlloc(io, options.module_path, allocator, .limited(max_module_bytes)) catch |err| switch (err) {
        error.FileNotFound => return Error.ModuleNotFound,
        else => |other| return other,
    };
    defer allocator.free(engine_module);
    if (checkModule(engine_module)) |problem| {
        var buffer: [256]u8 = undefined;
        log.err("{s}: {s}", .{ options.module_path, problem.describe(&buffer) });
        return Error.NotAWebModule;
    }
    // A project with its own Zig ships a module of its own: the engine
    // archive beside that one, linked with `src/` (D30 (9)), checked the same way.
    var linked: ?NativeLink = if (has_native) try linkNative(options, project.root, report) else null;
    defer if (linked) |*done| done.deinit(allocator);
    const module = if (linked) |done| done.bytes else engine_module;

    const parent = try outParent(allocator, io, &project, options.out_dir);
    defer allocator.free(parent);
    const folder_name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ sanitised, dir_suffix });
    defer allocator.free(folder_name);
    const root = try std.fs.path.join(allocator, &.{ parent, folder_name });
    errdefer allocator.free(root);
    if (containsPath(root, project.root)) return Error.OutputContainsProject;
    const zip_path: ?[]u8 = if (!options.zip) null else if (options.zip_path) |given| try allocator.dupe(u8, given) else blk: {
        const zip_name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ sanitised, zip_suffix });
        defer allocator.free(zip_name);
        break :blk try std.fs.path.join(allocator, &.{ parent, zip_name });
    };
    errdefer if (zip_path) |path| allocator.free(path);
    try prepareRoot(io, root);

    // 1. The page, then the module.
    var page_bytes: u64 = 0;
    for (options.page) |file| {
        try writeInto(allocator, io, root, file.name, file.bytes);
        page_bytes += file.bytes.len;
    }
    try writeInto(allocator, io, root, module_file, module);
    const fonts = options.fonts orelse default_fonts;
    for (fonts) |face| {
        try writeInto(allocator, io, root, face.name, face.bytes);
        page_bytes += face.bytes.len;
    }
    if (fonts.len == 0) log.warn("this build carries no faces for the page's screens and HUD (fonts/): their text falls back to the browser's sans-serif", .{});
    // The licences of what the module and the faces are built from, beside the page
    // (docs/PACKAGING.md -> "Licences and notices").
    const written = try notices.writeInto(allocator, io, root);

    // 2. The game, in the single-file payload's layout, with the launch file first.
    const window = bundle.readWindow(allocator, io, &project);
    const launch_json = try launch_mod.render(allocator, .{
        .project = launch_mod.default_project_dir,
        .title = if (window.title().len > 0) window.title() else sanitised,
        .width = window.width,
        .height = window.height,
        .fullscreen = window.fullscreen,
        .vsync = window.vsync,
        .version = metadata.version,
        .engine = @import("../version.zig").engine,
        .author = metadata.author,
        .icon = metadata.icon,
    });
    defer allocator.free(launch_json);
    const archive_path = try std.fs.path.join(allocator, &.{ root, web_archive.file_name });
    defer allocator.free(archive_path);
    var excluded: [2][]const u8 = .{ root, "" };
    var excluded_len: usize = 1;
    if (zip_path) |path| {
        excluded[1] = path;
        excluded_len = 2;
    }
    const archived = try web_archive.write(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project.root,
        .launch_json = launch_json,
        .out_path = archive_path,
        .exclude = excluded[0..excluded_len],
    });

    // 3. The zip: index.html at its root, which is what itch.io's HTML5 player looks for.
    var zip_bytes: u64 = 0;
    if (zip_path) |path| {
        const zipped = try publish_zip.write(allocator, io, root, path, .{});
        zip_bytes = zipped.file_bytes;
    }

    const owned_name = try allocator.dupe(u8, sanitised);
    return .{
        .allocator = allocator,
        .root = root,
        .name = owned_name,
        .zip_path = zip_path,
        .zip_bytes = zip_bytes,
        .module_bytes = module.len,
        .page_bytes = page_bytes,
        .fonts = fonts.len,
        .archive = archived,
        .total_files = options.page.len + fonts.len + 2 + written.files,
        .total_bytes = page_bytes + module.len + archived.archive_bytes + written.bytes,
        .native_linked = linked != null,
        .native_compiled = if (linked) |done| done.compiled else false,
    };
}

/// The module a native project's link made, read whole.
const NativeLink = struct {
    bytes: []u8,
    compiled: bool,

    fn deinit(self: *NativeLink, allocator: Allocator) void {
        allocator.free(self.bytes);
    }
};

/// `libzigame-web.a` beside `module_path` (`zig build web` installs both into
/// `zig-out/web/`), owned.
pub fn archivePath(allocator: Allocator, module_path: []const u8) Allocator.Error![]u8 {
    const folder = std.fs.path.dirname(module_path) orelse ".";
    return std.fs.path.join(allocator, &.{ folder, native_mod.web_link.archive_file });
}

comptime {
    // The file `zig build web` installs and the one a release pins are one name.
    std.debug.assert(std.mem.eql(u8, native_mod.web_link.archive_file, runtimes.web_archive_file));
}

/// `archivePath(module_path)` when that file is there, owned; else null (the
/// CLI and `/publish` then take the archive this engine pins:
/// `runtimes.ensureWebFile(.archive)`).
pub fn findArchive(allocator: Allocator, io: std.Io, module_path: []const u8) Allocator.Error!?[]u8 {
    const path = try archivePath(allocator, module_path);
    Dir.cwd().access(io, path, .{}) catch {
        allocator.free(path);
        return null;
    };
    return path;
}

/// Why a native project's browser build cannot link: no engine archive at
/// `archive` (owned by `allocator`).
pub fn missingArchive(allocator: Allocator, archive: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "this project has native code (src/root.zig), and the browser build links it into the module with the engine archive {s}, which is not at {s}: build both with `zig build web`", .{ native_mod.web_link.archive_file, archive });
}

/// Why it cannot link when no archive is beside the module (`beside`) and this
/// engine pins none to download (a release made before it carried one); the
/// CLI and the publish plan say it (owned by `allocator`).
pub fn unpinnedArchive(allocator: Allocator, beside: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "this project has native code (src/root.zig), and the browser build links it into the module with the engine archive {s}: none is at {s}, and this zigame pins none to download: build both with `zig build web`, and name that module with --wasm or {s}", .{ native_mod.web_link.archive_file, beside, module_env });
}

/// **The project's own Zig, linked into the module** (the rule (9),
/// docs/WEB.md -> "Native code"): `src/` compiled for wasm32-wasi with the
/// pinned Zig and linked with the engine archive (`native/web_link.zig`), the
/// result held to `checkModule` like any module. No archive, no compiler or a
/// `src/` that does not compile refuses the build with the sentence or the
/// `src/root.zig:<line>` errors in `report`, before anything is written.
fn linkNative(options: Options, project_root: []const u8, report: ?*bundle.Report) !NativeLink {
    const allocator = options.allocator;
    const io = options.io;
    const archive = if (options.archive_path) |given| try allocator.dupe(u8, given) else try archivePath(allocator, options.module_path);
    defer allocator.free(archive);
    const archive_real = Dir.cwd().realPathFileAlloc(io, archive, allocator) catch {
        const message = try missingArchive(allocator, archive);
        defer allocator.free(message);
        try refuse(allocator, report, message);
        return Error.ProjectInvalid;
    };
    defer allocator.free(archive_real);

    const found = try native_mod.compiler.find(allocator, io, options.compiler_search);
    const compiler_path = switch (found) {
        .found => |hit| hit.path,
        .missing => |missing| {
            defer allocator.free(missing.report);
            const message = try std.fmt.allocPrint(allocator, "this project has native code (src/root.zig), and linking it into the browser module needs Zig {s}; none was found (set ZIGAME_ZIG, or put it in zig/ beside zigame):\n{s}", .{ native_mod.compiler.pinned_version, missing.report });
            defer allocator.free(message);
            try refuse(allocator, report, message);
            return Error.ProjectInvalid;
        },
    };
    defer allocator.free(compiler_path);

    var outcome = try native_mod.web_link.link(.{
        .allocator = allocator,
        .io = io,
        .project_root = project_root,
        .compiler = compiler_path,
        .archive = archive_real,
        .exports = &(required_exports ++ bridge_exports),
    });
    defer outcome.deinit(allocator);
    if (!outcome.ok) {
        const taken = outcome.diagnostics;
        outcome.diagnostics = &.{};
        try takeDiagnostics(allocator, report, taken);
        return Error.ProjectInvalid;
    }
    const path = outcome.module_path.?;
    const bytes = try Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_module_bytes));
    errdefer allocator.free(bytes);
    if (checkModule(bytes)) |problem| {
        var buffer: [256]u8 = undefined;
        log.err("{s}: the module linked with src/ {s}", .{ path, problem.describe(&buffer) });
        return Error.NotAWebModule;
    }
    log.info("src/ linked into the browser module ({s}{s})", .{ path, if (outcome.compiled) "" else ", reused" });
    return .{ .bytes = bytes, .compiled = outcome.compiled };
}

/// One error about `src/root.zig` added to `report`'s diagnostics.
fn refuse(allocator: Allocator, report: ?*bundle.Report, message: []const u8) !void {
    log.err("{s}", .{message});
    const one = blk: {
        const owned_message = try allocator.dupe(u8, message);
        errdefer allocator.free(owned_message);
        const path = try allocator.dupe(u8, native_mod.compiler.root_file);
        errdefer allocator.free(path);
        const list = try allocator.alloc(api.Diagnostic, 1);
        list[0] = .{ .severity = .err, .message = owned_message, .path = path };
        break :blk list;
    };
    try takeDiagnostics(allocator, report, one);
}

/// `extra` (taken over) added to `report`'s diagnostics; freed when there is no report.
fn takeDiagnostics(allocator: Allocator, report: ?*bundle.Report, extra: []api.Diagnostic) !void {
    const slot = report orelse return validate.freeDiagnostics(allocator, extra);
    const before = slot.diagnostics;
    // `joinDiagnostics` frees both on a failure: the report must not keep them.
    slot.diagnostics = &.{};
    slot.diagnostics = try bundle.joinDiagnostics(allocator, before, extra);
}

/// Validate the project and refuse the build on any error diagnostic (as `bundle.build` does).
/// A project's native components are part of what its scenes may say: `src/` is built
/// for this machine and registered first, as the folder bundle does.
fn checkProject(allocator: Allocator, io: std.Io, project: *const project_mod.Project, has_native: bool, report: ?*bundle.Report) !void {
    // Every script's declared fields known, as the folder bundle's check does
    // (`bundle.checkProject`): a Script field's value in a scene is not a typo.
    var fields: @import("../scripting/fields_registry.zig").FieldsRegistry = undefined;
    try fields.init(allocator, project.root);
    defer fields.deinit();
    // Destroyed before the registry is freed (defers run last-first).
    const native = if (has_native) try native_mod.Native.create(allocator, io, project.root, .build) else null;
    defer if (native) |loaded| loaded.destroy();
    if (native) |loaded| loaded.start(&fields.registry);
    const generic = try validate.validateProject(allocator, project, &fields.registry);
    const diagnostics = if (native) |loaded| blk: {
        errdefer validate.freeDiagnostics(allocator, generic);
        const built = try loaded.diagnose(allocator);
        break :blk try bundle.joinDiagnostics(allocator, built, generic);
    } else generic;
    const ok = validate.isOk(diagnostics);
    if (report) |slot| {
        slot.diagnostics = diagnostics;
    } else {
        validate.freeDiagnostics(allocator, diagnostics);
    }
    if (!ok) return Error.ProjectInvalid;
}

/// `<out>` (or `<project>/dist`), created and made absolute so "does the web folder contain
/// the project?" is a real test.
fn outParent(allocator: Allocator, io: std.Io, project: *const project_mod.Project, out_dir: ?[]const u8) ![]u8 {
    const base = if (out_dir) |given| try allocator.dupe(u8, given) else try std.fs.path.join(allocator, &.{ project.root, bundle.default_out_dir });
    defer allocator.free(base);
    try Dir.cwd().createDirPath(io, base);
    const real = try Dir.cwd().realPathFileAlloc(io, base, allocator);
    defer allocator.free(real);
    return allocator.dupe(u8, real);
}

/// Empty a previous web build, or refuse a folder that holds something else.
fn prepareRoot(io: std.Io, root: []const u8) !void {
    const cwd = Dir.cwd();
    if (cwd.access(io, root, .{})) |_| {
        if (isWebBuild(io, root)) {
            try cwd.deleteTree(io, root);
        } else if (!try isEmptyDir(io, root)) {
            return Error.OutputNotEmpty;
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |other| return other,
    }
    try cwd.createDirPath(io, root);
}

/// A folder with `game.tar` and `zigame.js` in it is one of ours and may be replaced.
fn isWebBuild(io: std.Io, root: []const u8) bool {
    for ([_][]const u8{ web_archive.file_name, "zigame.js" }) |file| {
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "{s}{c}{s}", .{ root, std.fs.path.sep, file }) catch return false;
        Dir.cwd().access(io, path, .{}) catch return false;
    }
    return true;
}

fn isEmptyDir(io: std.Io, path: []const u8) !bool {
    var dir = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => return false,
        else => |other| return other,
    };
    defer dir.close(io);
    var iterator = dir.iterate();
    return (try iterator.next(io)) == null;
}

/// `bytes` at `<folder>/<file_name>`; a `/` in the name is a subfolder (`fonts/…`), made first.
fn writeInto(allocator: Allocator, io: std.Io, folder: []const u8, file_name: []const u8, bytes: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ folder, file_name });
    defer allocator.free(path);
    if (std.fs.path.dirname(path)) |parent| try Dir.cwd().createDirPath(io, parent);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

/// True when `path` is `inner` or contains it.
fn containsPath(path: []const u8, inner: []const u8) bool {
    if (inner.len < path.len) return false;
    if (!pathEql(inner[0..path.len], path)) return false;
    if (inner.len == path.len) return true;
    return inner[path.len] == '/' or inner[path.len] == '\\';
}

fn pathEql(left: []const u8, right: []const u8) bool {
    if (@import("builtin").os.tag == .windows) return std.ascii.eqlIgnoreCase(left, right);
    return std.mem.eql(u8, left, right);
}
