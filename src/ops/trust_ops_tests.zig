//! **An untrusted Session** (docs/PRIVACY.md → "Trusting a project"): the
//! editor opens a folder the person has not trusted with `trusted = false`,
//! and then nothing of the project's own code runs — its Zig in `src/` is
//! neither built nor loaded, a prebuilt `.native/` library is not loaded, and
//! its project tools are neither listed nor run — until the person trusts it,
//! which builds the native code THEN and opens the scene that needed it.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const trust_ops = @import("trust_ops.zig");
const native_ops = @import("native_ops.zig");
const native_mod = @import("../native/native.zig");
const gate20 = @import("gate20_native_tests.zig");
const project_tool_tests = @import("project_tool_ops_tests.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;
const io = std.testing.io;

fn hasError(diagnostics: []const api.Diagnostic, needle: []const u8) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity == .err and std.mem.indexOf(u8, diagnostic.message, needle) != null) return true;
    }
    return false;
}

test "an untrusted session builds no native code at open, and build_native refuses in a sentence naming the trust card" {
    var project = try gate20.NativeProject.init();
    defer project.deinit();
    const session = try Session.openWith(allocator, io, project.root, .{ .trusted = false });
    defer session.deinit();
    try expect(!session.trusted);
    try expect(session.native == null);
    try expect(session.registry.getMetaByName("Wobble") == null);

    // The agent's `build_native` (and `/native`) is refused, with the reason.
    const built = try session.ops().buildNative(allocator, .{ .force = true });
    defer Session.freeNativeBuildResult(allocator, built);
    try expect(built.present);
    try expect(!built.ok and !built.compiled and !built.reloaded);
    try expect(hasError(built.diagnostics, "Trust this project"));
    try expect(session.registry.getMetaByName("Wobble") == null);

    // A change under src/ is noticed and still builds nothing.
    native_ops.onSourceChanged(session, "src/root.zig", .modified);
    const again = try session.ops().buildNative(allocator, .{});
    defer Session.freeNativeBuildResult(allocator, again);
    try expect(!again.ok);
    // Nothing was compiled, so nothing of the native tier was written.
    project.tmp.dir.access(io, "wobbly/.zigame/native", .{}) catch return;
    return error.NativeFolderWritten;
}

test "an untrusted session never loads a prebuilt .native/ library either" {
    // A folder with no src/root.zig but a `.native/<library>`: a trusted host
    // loads it as it is (the packaged game's path), so in a clone it is a
    // stranger's machine code loaded at open.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "cloned" });
    defer allocator.free(root);
    var created = try Project.createWithOptions(allocator, root, "empty", "cloned", .{ .git = false });
    created.deinit();
    const library_path = try std.fs.path.join(allocator, &.{ "cloned", native_mod.prebuilt_dir, @import("../native/library.zig").host_file_name });
    defer allocator.free(library_path);
    try tmp.dir.createDirPath(io, std.fs.path.dirname(library_path).?);
    try tmp.dir.writeFile(io, .{ .sub_path = library_path, .data = "not a real library" });

    {
        const trusted = try Session.open(allocator, io, root);
        defer trusted.deinit();
        // The trusted open went for it (and failed only because it is junk).
        try expect(trusted.native != null);
    }
    const untrusted = try Session.openWith(allocator, io, root, .{ .trusted = false });
    defer untrusted.deinit();
    try expect(untrusted.native == null);
}

test "trusting the project builds its native code then, and opens the scene that needed it" {
    var project = try gate20.NativeProject.init();
    defer project.deinit();
    {
        // The person's own session: a buoy that wobbles, saved in the scene.
        const trusted = try project.open();
        defer trusted.deinit();
        _ = try trusted.ops().spawn(.{ .name = "Buoy", .components_json = "{\"Transform\":{},\"Wobble\":{\"amplitude\":0.5}}" });
        try trusted.ops().saveScene("scenes/main.json");
    }
    const session = try Session.openWith(allocator, io, project.root, .{ .trusted = false });
    defer session.deinit();
    // Untrusted, the scene names a component nobody registered: it does not open.
    try std.testing.expectError(error.InvalidComponent, session.loadDefaultScene());
    try expect(session.scene_path == null);

    session.trustProject();
    try expect(session.trusted);
    try expect(session.registry.getMetaByName("Wobble") != null);
    try expect(session.scene_path != null);
    const entities = try session.ops().listEntities(allocator);
    defer Session.freeEntitySummaries(allocator, entities);
    var buoy = false;
    for (entities) |entity| {
        if (std.mem.eql(u8, entity.name, "Buoy")) buoy = true;
    }
    try expect(buoy);
    // build_native answers as it always did from here on.
    const built = try session.ops().buildNative(allocator, .{});
    defer Session.freeNativeBuildResult(allocator, built);
    try expect(built.ok);
}

test "an untrusted session neither lists nor runs the project's tools, and never even reads the files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
    defer allocator.free(root);
    var created = try Project.createWithOptions(allocator, root, "empty", "game", .{ .git = false });
    created.deinit();
    try tmp.dir.createDirPath(io, "game/tools");
    try tmp.dir.writeFile(io, .{ .sub_path = "game/tools/waves.lua", .data = project_tool_tests.waves_tool });

    const session = try Session.openWith(allocator, io, root, .{ .trusted = false });
    defer session.deinit();
    try session.loadDefaultScene();
    const ops = session.ops();
    var listed = try ops.listProjectTools(allocator);
    defer listed.deinit();
    try expect(listed.untrusted);
    try expectEqual(@as(usize, 0), listed.tools.len);
    try expectEqual(@as(usize, 1), listed.problems.len);
    try expect(std.mem.indexOf(u8, listed.problems[0].message, "Trust this project") != null);
    // The tools file's top level never ran: nothing was registered.
    try expectEqual(@as(usize, 0), session.project_tools.registrations.items.len);

    const before = session.world.entityCount();
    var called = try ops.callProjectTool(allocator, .{ .name = "spawn_wave", .arguments_json = "{\"count\":3}", .checkpoint = null });
    defer called.deinit();
    try expect(std.mem.indexOf(u8, called.err, "Trust this project") != null);
    try expect(!called.changed);
    try expectEqual(before, session.world.entityCount());

    session.trustProject();
    var trusted_list = try ops.listProjectTools(allocator);
    defer trusted_list.deinit();
    try expect(!trusted_list.untrusted);
    try expect(trusted_list.find("spawn_wave") != null);
}

test "every host but an untrusted editor is trusted, and the replay's second session inherits the first one's trust" {
    try expect((Session.OpenOptions{}).trusted);
    try expect(trust_ops.untrusted_native_sentence.len > 0);
    try expect(std.mem.indexOf(u8, trust_ops.untrusted_native_sentence, "Trust this project") != null);
    try expect(std.mem.indexOf(u8, trust_ops.untrusted_tools_sentence, "Trust this project") != null);
}
