//! Tests for `zigame build --web` (`web.zig`): the folder, the zip itch.io takes, the refusals
//! and where the module is found. The page itself is `node tools/web/page-tests.mjs`; the page
//! running a build in a browser is `node tools/web/gate.mjs`.
const std = @import("std");
const web = @import("web.zig");
const bundle = @import("bundle.zig");
const out_folder = @import("out_folder.zig");
const archive = @import("archive.zig");
const project_mod = @import("../project/project.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

// ─── A module the page can run, and ones it cannot ──────────────────────────

const support = @import("web_test_support.zig");
const Export = support.Export;

fn fakeModule(imports: []const support.Import, exports: []const Export) ![]u8 {
    return support.module(allocator, imports, exports);
}

const abiExports = support.abiExports;

fn goodModule() ![]u8 {
    return support.goodModule(allocator);
}

// ─── A project ───────────────────────────────────────────────────────────────

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}) };
        sandbox.len = try sandbox.tmp.dir.realPath(io, &sandbox.buffer);
        return sandbox;
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }

    fn sub(self: *const Sandbox, rel: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.buffer[0..self.len], rel });
    }

    /// The top-down template, on 2D physics unless `physics_2d` is false. Caller frees.
    fn project(self: *const Sandbox, template: []const u8, physics_2d: bool) ![]u8 {
        const dir = try self.sub("project");
        errdefer allocator.free(dir);
        var created = try project_mod.Project.createWithOptions(allocator, dir, template, "Web Game", .{ .git = false });
        defer created.deinit();
        if (physics_2d) try created.setManifestKey(allocator, "physics", "\"2d\"");
        return dir;
    }

    /// `bytes` written to `<sandbox>/<name>`; returns the path (caller frees).
    fn file(self: *const Sandbox, name: []const u8, bytes: []const u8) ![]u8 {
        const path = try self.sub(name);
        errdefer allocator.free(path);
        if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
        return path;
    }
};

fn readAll(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 << 20));
}

fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// The names in a zip's central directory, in order (caller frees each and the list).
fn zipNames(bytes: []const u8) ![][]u8 {
    const end = bytes[bytes.len - 22 ..];
    try expectEqualStrings("PK\x05\x06", end[0..4]);
    const count = std.mem.readInt(u16, end[10..12], .little);
    var at: usize = std.mem.readInt(u32, end[16..20], .little);
    const names = try allocator.alloc([]u8, count);
    var made: usize = 0;
    errdefer {
        for (names[0..made]) |name| allocator.free(name);
        allocator.free(names);
    }
    while (made < count) : (made += 1) {
        try expectEqualStrings("PK\x01\x02", bytes[at..][0..4]);
        const name_len = std.mem.readInt(u16, bytes[at + 28 ..][0..2], .little);
        const extra_len = std.mem.readInt(u16, bytes[at + 30 ..][0..2], .little);
        const comment_len = std.mem.readInt(u16, bytes[at + 32 ..][0..2], .little);
        names[made] = try allocator.dupe(u8, bytes[at + 46 ..][0..name_len]);
        at += 46 + name_len + extra_len + comment_len;
    }
    return names;
}

fn freeNames(names: [][]u8) void {
    for (names) |name| allocator.free(name);
    allocator.free(names);
}

// ─── The tests ───────────────────────────────────────────────────────────────

test "build --web writes the page, the module and game.tar, and a zip with index.html at its root" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project = try sandbox.project("top_down_2d", true);
    defer allocator.free(project);
    const module = try goodModule();
    defer allocator.free(module);
    const module_path = try sandbox.file("zigame.wasm", module);
    defer allocator.free(module_path);

    var result = try web.build(.{ .allocator = allocator, .io = io, .project_dir = project, .module_path = module_path }, null);
    defer result.deinit();
    try expectEqualStrings("Web Game", result.name);
    try expect(std.mem.endsWith(u8, result.root, "Web Game-web"));
    for (web.page_files) |page_file| {
        const path = try std.fs.path.join(allocator, &.{ result.root, page_file.name });
        defer allocator.free(path);
        const written = try readAll(path);
        defer allocator.free(written);
        try expect(std.mem.eql(u8, page_file.bytes, written));
    }
    const shipped_path = try std.fs.path.join(allocator, &.{ result.root, web.module_file });
    defer allocator.free(shipped_path);
    const shipped = try readAll(shipped_path);
    defer allocator.free(shipped);
    try expect(std.mem.eql(u8, module, shipped));

    // game.tar: the launch file first (the page takes its title from it), then the project.
    const tar_path = try std.fs.path.join(allocator, &.{ result.root, "game.tar" });
    defer allocator.free(tar_path);
    var tar_file = try std.Io.Dir.cwd().openFile(io, tar_path, .{});
    defer tar_file.close(io);
    var buffer: [4096]u8 = undefined;
    var file_reader = tar_file.reader(io, &buffer);
    var reader = archive.Reader{ .in = &file_reader.interface };
    const first = (try reader.next()).?;
    try expectEqualStrings("zigame-launch.json", first.path);
    var launch_text: std.Io.Writer.Allocating = .init(allocator);
    defer launch_text.deinit();
    try reader.streamEntry(&launch_text.writer);
    try expect(std.mem.indexOf(u8, launch_text.written(), "\"title\"") != null);
    var saw_project = false;
    var saw_agent_files = false;
    while (try reader.next()) |entry| {
        if (std.mem.eql(u8, entry.path, "game/project.json")) saw_project = true;
        if (std.mem.startsWith(u8, entry.path, "game/.claude") or std.mem.eql(u8, entry.path, "game/AGENTS.md")) saw_agent_files = true;
    }
    try expect(saw_project);
    try expect(!saw_agent_files);

    // The zip itch.io takes: every file at the root, index.html among them, nothing else.
    try expect(std.mem.endsWith(u8, result.zip_path.?, "Web Game-web.zip"));
    const zip = try readAll(result.zip_path.?);
    defer allocator.free(zip);
    try expectEqual(@as(u64, zip.len), result.zip_bytes);
    const names = try zipNames(zip);
    defer freeNames(names);
    // zigame-audio.js is the AudioWorklet processor zigame.js loads by that name, beside itself.
    // THIRD_PARTY_NOTICES.md and zigame-LICENSE.txt: the licences of what the module and the
    // faces are made of (docs/PACKAGING.md -> "Licences and notices").
    const expected = [_][]const u8{ "THIRD_PARTY_NOTICES.md", "game.tar", "index.html", "wgpu-layout.js", "zigame-LICENSE.txt", "zigame-audio.js", "zigame-net.js", "zigame-touch.js", "zigame-typing.js", "zigame-ui.js", "zigame-webgpu.js", "zigame.js", "zigame.wasm" };
    try expectEqual(expected.len, names.len);
    for (expected, names) |want, name| try expectEqualStrings(want, name);
    // A test binary has no design system to hand over: no faces, and the page falls back.
    try expectEqual(@as(usize, 0), result.fonts);
    try expectEqual(@as(usize, 13), result.total_files);
}

test "a browser build takes along what project.json names under publish.include, and leaves its like behind" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project = try sandbox.project("empty", true);
    defer allocator.free(project);
    {
        var opened = try project_mod.Project.open(allocator, project);
        defer opened.deinit();
        try opened.setManifestKey(allocator, "publish", "{\"include\":[\"server/prod.env\"]}");
        try opened.writeFile("server/prod.env", "what the game itself reads");
        try opened.writeFile("server/test.env", "a key of somebody's");
    }
    const module = try goodModule();
    defer allocator.free(module);
    const module_path = try sandbox.file("zigame.wasm", module);
    defer allocator.free(module_path);
    var result = try web.build(.{ .allocator = allocator, .io = io, .project_dir = project, .module_path = module_path, .zip = false }, null);
    defer result.deinit();
    const tar_path = try std.fs.path.join(allocator, &.{ result.root, "game.tar" });
    defer allocator.free(tar_path);
    const bytes = try readAll(tar_path);
    defer allocator.free(bytes);
    try expect(std.mem.indexOf(u8, bytes, "what the game itself reads") != null);
    try expect(std.mem.indexOf(u8, bytes, "a key of somebody's") == null);
}

test "the faces the page paints its screens with go under fonts/, and into the zip" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project = try sandbox.project("top_down_2d", true);
    defer allocator.free(project);
    const module = try goodModule();
    defer allocator.free(module);
    const module_path = try sandbox.file("zigame.wasm", module);
    defer allocator.free(module_path);
    var faces: [web.font_files.len]web.PageFile = undefined;
    for (&faces, web.font_files) |*face, name| face.* = .{ .name = name, .bytes = name };

    var result = try web.build(.{ .allocator = allocator, .io = io, .project_dir = project, .module_path = module_path, .fonts = &faces }, null);
    defer result.deinit();
    try expectEqual(@as(usize, 3), result.fonts);
    for (web.font_files) |name| {
        const path = try std.fs.path.join(allocator, &.{ result.root, name });
        defer allocator.free(path);
        const written = try readAll(path);
        defer allocator.free(written);
        try expectEqualStrings(name, written);
    }
    const zip = try readAll(result.zip_path.?);
    defer allocator.free(zip);
    const names = try zipNames(zip);
    defer freeNames(names);
    // The zip keeps the folder's shape: `fonts/` beside index.html, where zigame-ui.js looks.
    // (THIRD_PARTY_NOTICES.md sorts first: it carries the faces' licence.)
    try expectEqualStrings("THIRD_PARTY_NOTICES.md", names[0]);
    try expectEqualStrings("fonts/Geist-Bold.ttf", names[1]);
    try expectEqualStrings("fonts/Geist-Regular.ttf", names[2]);
    try expectEqualStrings("fonts/GeistMono-Regular.ttf", names[3]);
    try expectEqual(@as(usize, 16), names.len);
    try expectEqual(@as(usize, 16), result.total_files);
}

test "a 3D-physics game builds for the browser: the web build has Jolt (the unmodified top-down template)" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    // `physics` left at its 3D default, with a CharacterBody and static walls.
    const project = try sandbox.project("top_down_2d", false);
    defer allocator.free(project);
    const module = try goodModule();
    defer allocator.free(module);
    const module_path = try sandbox.file("zigame.wasm", module);
    defer allocator.free(module_path);
    var result = try web.build(.{ .allocator = allocator, .io = io, .project_dir = project, .module_path = module_path }, null);
    defer result.deinit();
    const tar = try std.fs.path.join(allocator, &.{ result.root, "game.tar" });
    defer allocator.free(tar);
    try expect(exists(tar));
}

test "a project that fails check is refused, with its diagnostics in the report" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project = try sandbox.project("top_down_2d", true);
    defer allocator.free(project);
    const broken = try std.fs.path.join(allocator, &.{ project, "scenes", "main.json" });
    defer allocator.free(broken);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = broken, .data = "{ not a scene" });
    const module = try goodModule();
    defer allocator.free(module);
    const module_path = try sandbox.file("zigame.wasm", module);
    defer allocator.free(module_path);
    var report = bundle.Report{};
    defer report.deinit(allocator);
    try expectError(error.ProjectInvalid, web.build(.{ .allocator = allocator, .io = io, .project_dir = project, .module_path = module_path }, &report));
    try expect(report.diagnostics.len > 0);
}

test "a file that is not the web game module is refused, saying what it lacks, and nothing is written" {
    try expectEqual(web.ModuleProblem.not_wasm, web.checkModule("MZ this is an exe").?);
    const good = try goodModule();
    defer allocator.free(good);
    try expectEqual(@as(?web.ModuleProblem, null), web.checkModule(good));
    try expectEqual(web.ModuleProblem.not_wasm, web.checkModule(good[0 .. good.len - 3]).?);

    var buffer: [32]Export = undefined;
    const no_start = try fakeModule(&.{}, abiExports(&buffer, "zigame_web_start", false));
    defer allocator.free(no_start);
    try expectEqualStrings("zigame_web_start", web.checkModule(no_start).?.missing_export);

    const foreign = try fakeModule(&.{.{ .module = "env", .name = "emscripten_memcpy" }}, abiExports(&buffer, "", true));
    defer allocator.free(foreign);
    try expectEqualStrings("env", web.checkModule(foreign).?.foreign_import);

    // A module that draws needs the bridge's exports; one that does not, does not.
    const draws_without_bridge = try fakeModule(&.{.{ .module = "wgpu", .name = "wgpuCreateInstance" }}, abiExports(&buffer, "", false));
    defer allocator.free(draws_without_bridge);
    try expectEqualStrings("__indirect_function_table", web.checkModule(draws_without_bridge).?.missing_export);
    const headless = try fakeModule(&.{.{ .module = "wasi_snapshot_preview1", .name = "fd_write" }}, abiExports(&buffer, "", false));
    defer allocator.free(headless);
    try expectEqual(@as(?web.ModuleProblem, null), web.checkModule(headless));

    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project = try sandbox.project("top_down_2d", true);
    defer allocator.free(project);
    const bad_path = try sandbox.file("core.wasm", no_start);
    defer allocator.free(bad_path);
    try expectError(error.NotAWebModule, web.build(.{ .allocator = allocator, .io = io, .project_dir = project, .module_path = bad_path }, null));
    const missing = try sandbox.sub("nowhere/zigame.wasm");
    defer allocator.free(missing);
    try expectError(error.ModuleNotFound, web.build(.{ .allocator = allocator, .io = io, .project_dir = project, .module_path = missing }, null));
    const out = try std.fs.path.join(allocator, &.{ project, "dist", "Web Game-web" });
    defer allocator.free(out);
    try expect(!exists(out));
}

test "a rebuild replaces its own web folder; a folder that is not one is never emptied" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project = try sandbox.project("top_down_2d", true);
    defer allocator.free(project);
    const module = try goodModule();
    defer allocator.free(module);
    const module_path = try sandbox.file("zigame.wasm", module);
    defer allocator.free(module_path);
    const out = try sandbox.sub("site");
    defer allocator.free(out);
    const options: web.Options = .{ .allocator = allocator, .io = io, .project_dir = project, .module_path = module_path, .out_dir = out, .zip = false };

    var first = try web.build(options, null);
    const stale = try std.fs.path.join(allocator, &.{ first.root, "stale.txt" });
    defer allocator.free(stale);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = stale, .data = "from before" });
    first.deinit();
    var second = try web.build(options, null);
    defer second.deinit();
    try expect(!exists(stale));
    try expectEqual(@as(?[]u8, null), second.zip_path);

    const other = try sandbox.file("site/Other-web/notes.txt", "someone's files");
    defer allocator.free(other);
    try expectError(error.OutputNotEmpty, web.build(.{ .allocator = allocator, .io = io, .project_dir = project, .module_path = module_path, .out_dir = out, .name = "Other", .zip = false }, null));
    try expect(exists(other));
}

test "a web build that stopped halfway, by itself or from outside, does not block the next one" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project = try sandbox.project("top_down_2d", true);
    defer allocator.free(project);
    const module = try goodModule();
    defer allocator.free(module);
    const module_path = try sandbox.file("zigame.wasm", module);
    defer allocator.free(module_path);
    const out = try sandbox.sub("site");
    defer allocator.free(out);
    const root = try std.fs.path.join(allocator, &.{ out, "Web Game-web" });
    defer allocator.free(root);
    const options: web.Options = .{ .allocator = allocator, .io = io, .project_dir = project, .module_path = module_path, .out_dir = out, .zip = false };

    // Folders deeper than an archive takes: found with the page written already.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(allocator);
    try deep.print(allocator, "{s}/assets", .{project});
    for (0..bundle.max_depth) |_| try deep.appendSlice(allocator, "/deep");
    try std.Io.Dir.cwd().createDirPath(io, deep.items);
    try expectError(error.TooDeep, web.build(options, null));
    try expect(!exists(root));
    const first_level = try sandbox.sub("project/assets/deep");
    defer allocator.free(first_level);
    try std.Io.Dir.cwd().deleteTree(io, first_level);

    // A process that is ended tidies up nothing.
    const half = try sandbox.file("site/Web Game-web/half.js", "//");
    defer allocator.free(half);
    const mark = try sandbox.file("site/Web Game-web/" ++ out_folder.unfinished_name, "");
    defer allocator.free(mark);
    var built = try web.build(options, null);
    defer built.deinit();
    try std.testing.expectEqualStrings(root, built.root);
    try expect(!exists(half) and !exists(mark));
}

test "the module is found: --wasm first, then ZIGAME_WEB_WASM, then beside zigame (../web/zigame.wasm)" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const beside = try sandbox.file("prefix/web/zigame.wasm", "module");
    defer allocator.free(beside);
    const named = try sandbox.file("named.wasm", "module");
    defer allocator.free(named);
    const exe = try sandbox.sub("prefix/bin/zigame.exe");
    defer allocator.free(exe);

    // `prefix/bin/` itself is never made: the lookup must not walk through it (Linux resolves a
    // `..` through the folder, so `bin/../web` fails there when `bin` is missing).
    const from_exe = (try web.findModule(allocator, io, .{ .exe_path = exe })) orelse return error.NotFoundBesideZigame;
    defer allocator.free(from_exe);
    const expected = try std.fs.path.join(allocator, &.{ sandbox.buffer[0..sandbox.len], "prefix", "web", "zigame.wasm" });
    defer allocator.free(expected);
    try expectEqualStrings(expected, from_exe);
    const from_env = (try web.findModule(allocator, io, .{ .env = named, .exe_path = exe })).?;
    defer allocator.free(from_env);
    try expectEqualStrings(named, from_env);
    const from_flag = (try web.findModule(allocator, io, .{ .explicit = named, .env = "elsewhere.wasm", .exe_path = exe })).?;
    defer allocator.free(from_flag);
    try expectEqualStrings(named, from_flag);

    const nowhere = try sandbox.sub("nowhere.wasm");
    defer allocator.free(nowhere);
    try expectError(error.ModuleNotFound, web.findModule(allocator, io, .{ .explicit = nowhere, .exe_path = exe }));
    const lonely = try sandbox.sub("lonely/bin/zigame.exe");
    defer allocator.free(lonely);
    try expectEqual(@as(?[]u8, null), try web.findModule(allocator, io, .{ .exe_path = lonely }));
}
