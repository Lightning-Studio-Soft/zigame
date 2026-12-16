//! Packaging a project with native code (the rule (9), docs/PACKAGING.md
//! -> "Native code"): `zigame build` compiles `src/` for the bundle's platform
//! into `game/.native/`, a packaged game loads that file and never looks for a
//! compiler, a `src/` that does not build refuses the build with its
//! `path:line` errors, and the browser build links `src/` with the engine
//! archive, for a trusted project only, saying in a sentence what is missing.
const std = @import("std");
const bundle = @import("bundle.zig");
const web = @import("web.zig");
const native_mod = @import("../native/native.zig");
const gate20 = @import("../ops/gate20_native_tests.zig");
const native_build_tests = @import("../native/native_build_tests.zig");
const web_test_support = @import("web_test_support.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The native project with one wobbling entity saved in its default scene.
fn preparedProject() !gate20.NativeProject {
    var project = try gate20.NativeProject.init();
    errdefer project.deinit();
    const session = try project.open();
    defer session.deinit();
    _ = try session.ops().spawn(.{ .name = "Buoy", .components_json = "{\"Transform\":{\"position\":[0,1,0]},\"Wobble\":{\"amplitude\":0.75}}" });
    try session.ops().saveScene("scenes/main.json");
    return project;
}

fn standIn(dir: std.Io.Dir, name: []const u8, bytes: []const u8) ![]u8 {
    try dir.writeFile(io, .{ .sub_path = name, .data = bytes });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(io, &buffer);
    return std.fs.path.join(allocator, &.{ buffer[0..len], name });
}

fn heightOf(session: *Session, name: []const u8) !f32 {
    const list = try session.ops().listEntities(allocator);
    defer Session.freeEntitySummaries(allocator, list);
    for (list) |summary| {
        if (std.mem.eql(u8, summary.name, name)) return session.world.getComponent(summary.id, components.Transform).?.position[1];
    }
    return error.EntityMissing;
}

test "a bundle carries the library built for its platform, and the packaged game plays it without a compiler" {
    var project = try preparedProject();
    defer project.deinit();
    const launcher = try standIn(project.tmp.dir, "zigame.exe", "MZ this stands in for the zigame binary");
    defer allocator.free(launcher);
    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project.root,
        .executable = launcher,
        .customize_windows_executable = false,
        .target = .windows_x86_64,
        .host = .windows_x86_64,
    }, null);
    defer result.deinit();

    // game/.native/zigame-native.dll: a real Windows library (PE, "MZ").
    const library = try std.fs.path.join(allocator, &.{ result.root, bundle.game_dir, native_mod.prebuilt_dir, native_mod.library.fileName(.windows) });
    defer allocator.free(library);
    var head: [2]u8 = undefined;
    const file = try std.Io.Dir.cwd().openFile(io, library, .{});
    const read = try file.readPositionalAll(io, &head, 0);
    file.close(io);
    try expectEqual(@as(usize, 2), read);
    try expect(std.mem.eql(u8, &head, "MZ"));
    // The workshop stays behind: no build cache in the bundle.
    const game = try std.fs.path.join(allocator, &.{ result.root, bundle.game_dir });
    defer allocator.free(game);
    var game_dir = try std.Io.Dir.cwd().openDir(io, game, .{});
    defer game_dir.close(io);
    try std.testing.expectError(error.FileNotFound, game_dir.access(io, ".zigame", .{}));

    // The packaged game (what the launcher opens: never a compiler).
    if (@import("builtin").os.tag != .windows) return; // the library is for Windows
    const session = try Session.openWith(allocator, io, game, .{ .native = .prebuilt });
    defer session.deinit();
    const native = session.native orelse return error.NoNative;
    try expectEqual(native_mod.Mode.prebuilt, native.mode);
    try expect(native.compiler_path == null);
    try expect(session.registry.getMetaByName("Wobble") != null);
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    try session.ops().step(15);
    try std.testing.expectApproxEqAbs(@as(f32, 1.75), try heightOf(session, "Buoy"), 0.001);
}

test "a bundle for another platform carries that platform's library" {
    var project = try preparedProject();
    defer project.deinit();
    const launcher = try standIn(project.tmp.dir, "zigame-linux", "\x7fELF this stands in for a Linux zigame");
    defer allocator.free(launcher);
    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project.root,
        .executable = launcher,
        .target = .linux_x86_64,
        .host = .windows_x86_64,
    }, null);
    defer result.deinit();
    const library = try std.fs.path.join(allocator, &.{ result.root, bundle.game_dir, native_mod.prebuilt_dir, native_mod.library.fileName(.linux) });
    defer allocator.free(library);
    var head: [4]u8 = undefined;
    const file = try std.Io.Dir.cwd().openFile(io, library, .{});
    const read = try file.readPositionalAll(io, &head, 0);
    file.close(io);
    try expectEqual(@as(usize, 4), read);
    try expect(std.mem.eql(u8, &head, "\x7fELF"));
}

test "a project whose src/ does not build is not packaged, and the report names the line" {
    var project = try preparedProject();
    defer project.deinit();
    const broken = try native_build_tests.edited(allocator, native_build_tests.example_source, "        state.elapsed += ctx.dt();", "        state.elapsed += ctx.dt() + no_such_name;");
    defer allocator.free(broken);
    try project.writeSource(broken);
    const launcher = try standIn(project.tmp.dir, "zigame.exe", "MZ this stands in for the zigame binary");
    defer allocator.free(launcher);
    var report = bundle.Report{};
    defer report.deinit(allocator);
    try std.testing.expectError(error.ProjectInvalid, bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project.root,
        .executable = launcher,
        .customize_windows_executable = false,
    }, &report));
    var named = false;
    for (report.diagnostics) |item| {
        const path = item.path orelse continue;
        if (item.severity == .err and std.mem.eql(u8, path, "src/root.zig") and item.line != null and std.mem.indexOf(u8, item.message, "no_such_name") != null) named = true;
    }
    try expect(named);
}

/// A stand-in web game module beside the project (the page's ABI, no code).
fn standInModule(project: *gate20.NativeProject) ![]u8 {
    const module = try web_test_support.goodModule(allocator);
    defer allocator.free(module);
    return standIn(project.tmp.dir, "zigame.wasm", module);
}

fn mentions(report: *const bundle.Report, needle: []const u8) bool {
    for (report.diagnostics) |item| {
        if (item.severity == .err and std.mem.indexOf(u8, item.message, needle) != null) return true;
    }
    return false;
}

test "the browser build links a project's native code with the engine archive beside the module, and names it when it is not there" {
    // Validation sees the project's `Wobble` (the scene uses it) before the
    // archive is looked for: the refusal is about the archive, nothing else.
    var project = try preparedProject();
    defer project.deinit();
    const module_path = try standInModule(&project);
    defer allocator.free(module_path);
    var report = bundle.Report{};
    defer report.deinit(allocator);
    try std.testing.expectError(error.ProjectInvalid, web.build(.{ .allocator = allocator, .io = io, .project_dir = project.root, .module_path = module_path }, &report));
    try expect(mentions(&report, "libzigame-web.a"));
    try expect(mentions(&report, "zig build web"));
}

test "the browser build of a project nobody trusted builds none of its Zig, and says why" {
    var project = try preparedProject();
    defer project.deinit();
    const module_path = try standInModule(&project);
    defer allocator.free(module_path);
    var report = bundle.Report{};
    defer report.deinit(allocator);
    const compiled = native_mod.compiler.compileCount();
    try std.testing.expectError(error.ProjectInvalid, web.build(.{ .allocator = allocator, .io = io, .project_dir = project.root, .module_path = module_path, .native = .untrusted }, &report));
    try expectEqual(compiled, native_mod.compiler.compileCount());
    try expect(mentions(&report, "not trusted"));
}

test "the desktop bundle of a project nobody trusted builds none of its Zig, and says why" {
    var project = try preparedProject();
    defer project.deinit();
    const out = try std.fs.path.join(allocator, &.{ project.root, "..", "dist-untrusted" });
    defer allocator.free(out);
    var report = bundle.Report{};
    defer report.deinit(allocator);
    const compiled = native_mod.compiler.compileCount();
    try std.testing.expectError(error.ProjectInvalid, bundle.build(.{ .allocator = allocator, .io = io, .project_dir = project.root, .out_dir = out, .native = .untrusted }, &report));
    try expectEqual(compiled, native_mod.compiler.compileCount());
    try expect(mentions(&report, "not trusted"));
    // Refused before anything is written.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, out, .{}));
}

test "the browser build of a native project with no pinned Zig to link it says which version and where it looked" {
    var project = try preparedProject();
    defer project.deinit();
    const module_path = try standInModule(&project);
    defer allocator.free(module_path);
    const archive = try standIn(project.tmp.dir, native_mod.web_link.archive_file, "!<arch>\n");
    defer allocator.free(archive);
    var report = bundle.Report{};
    defer report.deinit(allocator);
    try std.testing.expectError(error.ProjectInvalid, web.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project.root,
        .module_path = module_path,
        .compiler_search = .{ .environment = false, .beside_engine = false, .engine_build = false, .path = false },
    }, &report));
    try expect(mentions(&report, native_mod.compiler.pinned_version));
}
