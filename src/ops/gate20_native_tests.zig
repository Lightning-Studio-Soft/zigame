//! **Phase 20, "Native components in Zig", as a headless scenario** (docs/PROJECT_FORMAT.md -> "Native code"): a project with `src/`
//! defining `Wobble` opens in a Session that builds it with the pinned Zig;
//! `check`, `get_schema`, `spawn` and the scene file know the component; Play
//! moves it deterministically; a broken `src/` answers a `src/root.zig:<line>`
//! error through `check` and `build_native` and keeps the world; a reshaped
//! struct reloads in place with the world kept; and Stop after that restores
//! the scene. Every step goes through `ops` — the doors the CLI, the MCP tools
//! and `/native` share. The packaged half (a Windows bundle carrying the
//! library, played with no compiler) is `native_package_tests.zig`.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const native_ops = @import("native_ops.zig");
const native_build_tests = @import("../native/native_build_tests.zig");
const project_mod = @import("../project/project.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A fresh project from the empty template with the example's `src/root.zig`.
pub const NativeProject = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    pub fn init() !NativeProject {
        const allocator = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "wobbly" });
        errdefer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, "empty", "wobbly", .{ .git = false });
        project.deinit();
        var self: NativeProject = .{ .tmp = tmp, .root = root };
        try self.writeSource(native_build_tests.example_source);
        return self;
    }

    pub fn writeSource(self: *NativeProject, source: []const u8) !void {
        try self.tmp.dir.createDirPath(std.testing.io, "wobbly/src");
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "wobbly/src/root.zig", .data = source });
    }

    pub fn open(self: *NativeProject) !*Session {
        const session = try Session.open(std.testing.allocator, std.testing.io, self.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return session;
    }

    pub fn deinit(self: *NativeProject) void {
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }
};

fn findEntity(session: *Session, allocator: std.mem.Allocator, name: []const u8) !api.Entity {
    const list = try session.ops().listEntities(allocator);
    defer Session.freeEntitySummaries(allocator, list);
    for (list) |summary| {
        if (std.mem.eql(u8, summary.name, name)) return summary.id;
    }
    return error.EntityMissing;
}

fn heightOf(session: *Session, entity: api.Entity) f32 {
    return session.world.getComponent(entity, components.Transform).?.position[1];
}

fn errorsIn(diagnostics: []const api.Diagnostic) usize {
    var count: usize = 0;
    for (diagnostics) |item| {
        if (item.severity == .err) count += 1;
    }
    return count;
}

fn hasDiagnostic(diagnostics: []const api.Diagnostic, severity: api.Severity, path: []const u8, needle: []const u8) bool {
    for (diagnostics) |item| {
        const at = item.path orelse continue;
        if (item.severity == severity and std.mem.eql(u8, at, path) and std.mem.indexOf(u8, item.message, needle) != null) return true;
    }
    return false;
}

test "gate 20: a project's Zig component is built, known to every door, saved, played, broken, reshaped and stopped — the world kept throughout" {
    const allocator = std.testing.allocator;
    var project = try NativeProject.init();
    defer project.deinit();

    // ─── Open: the Session builds src/ and the registry has Wobble ───────
    const session = try project.open();
    var session_open = true;
    defer if (session_open) session.deinit();
    const ops = session.ops();
    const report = try ops.check(allocator);
    defer Session.freeCheckResult(allocator, report);
    if (!report.ok) {
        for (report.diagnostics) |item| std.debug.print("{s}:{?d}: {s}\n", .{ item.path orelse "", item.line, item.message });
    }
    try expect(report.ok);
    try expect(session.registry.getMetaByName("Wobble") != null);

    // ─── get_schema knows it, field by field, with the tooltips ──────────
    const wobble_schema = try ops.schema(allocator, "Wobble");
    defer allocator.free(wobble_schema);
    try expect(std.mem.indexOf(u8, wobble_schema, "\"amplitude\"") != null);
    try expect(std.mem.indexOf(u8, wobble_schema, "How far from where it started it goes, in metres.") != null);
    const scene_schema = try ops.schema(allocator, null);
    defer allocator.free(scene_schema);
    try expect(std.mem.indexOf(u8, scene_schema, "\"Wobble\"") != null);

    // ─── spawn with it, save the scene, read it back in another session ──
    const buoy = try ops.spawn(.{ .name = "Buoy", .components_json = "{\"Transform\":{\"position\":[0,1,0]},\"Wobble\":{\"amplitude\":0.75}}" });
    try ops.saveScene("scenes/main.json");
    const saved = try session.project.readFile(allocator, "scenes/main.json", 1 << 20);
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "\"Wobble\"") != null);
    try expect(std.mem.indexOf(u8, saved, "0.75") != null);
    try expect(std.mem.indexOf(u8, saved, "elapsed") == null); // runtime state is never saved
    // Lua reaches it through the registry like a built-in (the console, `eval`, scripts).
    const lua = try ops.eval(allocator, .{ .source = "Buoy.Wobble.amplitude" });
    defer Session.freeEvalResult(allocator, lua);
    try expectEqualStrings("", lua.err);
    try expectEqualStrings("0.75", lua.value);
    {
        const second = try project.open();
        defer second.deinit();
        const detail = try second.ops().getEntity(allocator, try findEntity(second, allocator, "Buoy"));
        defer Session.freeEntityDetail(allocator, detail);
        try expect(std.mem.indexOf(u8, detail.components_json, "\"Wobble\"") != null);
        try expect(std.mem.indexOf(u8, detail.components_json, "0.75") != null);
        // The second session reused the first one's build: nothing compiled.
        try expect(!second.native.?.last_rebuilt);
    }

    // ─── Play: the native system moves it, deterministically ─────────────
    try ops.setPlayState(.playing);
    try ops.step(15); // a quarter period at 1 Hz: up by the amplitude
    try std.testing.expectApproxEqAbs(@as(f32, 1.75), heightOf(session, buoy), 0.001);
    const played = try ops.getState(allocator, .{});
    defer Session.freeStateResult(allocator, played);
    {
        const again = try project.open();
        defer again.deinit();
        try again.ops().setPlayState(.playing);
        try again.ops().step(15);
        const replayed = try again.ops().getState(allocator, .{});
        defer Session.freeStateResult(allocator, replayed);
        try expectEqual(played.digest, replayed.digest);
    }

    // ─── build_native: what is loaded, from the build the open made ──────
    {
        const built = try ops.buildNative(allocator, .{});
        defer Session.freeNativeBuildResult(allocator, built);
        try expect(built.present and built.ok and !built.compiled);
        try expectEqual(@as(usize, 1), built.components.len);
        try expectEqualStrings("Wobble", built.components[0].name);
        try expectEqual(@as(usize, 4), built.components[0].fields.len);
        try expectEqualStrings("wobble", built.systems[0]);
        try expect(std.mem.startsWith(u8, built.library, ".zigame/native/"));
    }

    // ─── Broken: the watcher only marks it stale; check says so ──────────
    const broken_line = "        state.elapsed += ctx.dt();";
    const broken = try native_build_tests.edited(allocator, native_build_tests.example_source, broken_line, "        state.elapsed += ctx.dt() + no_such_name;");
    defer allocator.free(broken);
    try project.writeSource(broken);
    native_ops.onSourceChanged(session, "src/root.zig", .modified);
    {
        const stale = try ops.check(allocator);
        defer Session.freeCheckResult(allocator, stale);
        try expect(hasDiagnostic(stale.diagnostics, .warn, "src/root.zig", "src/ changed"));
    }
    // …and the person's build answers the compiler's line, keeping the world.
    const entities_before = session.world.entityCount();
    {
        const failed = try ops.buildNative(allocator, .{});
        defer Session.freeNativeBuildResult(allocator, failed);
        try expect(failed.present and !failed.ok and failed.compiled and !failed.reloaded);
        try expect(hasDiagnostic(failed.diagnostics, .err, "src/root.zig", "no_such_name"));
        var line: ?u32 = null;
        for (failed.diagnostics) |item| {
            if (item.severity == .err) line = item.line;
        }
        const at = std.mem.indexOf(u8, native_build_tests.example_source, broken_line).?;
        try expectEqual(@as(u32, @intCast(std.mem.count(u8, native_build_tests.example_source[0..at], "\n") + 1)), line.?);
    }
    const errors_now = try ops.check(allocator);
    defer Session.freeCheckResult(allocator, errors_now);
    try expect(!errors_now.ok);
    try expect(hasDiagnostic(errors_now.diagnostics, .err, "src/root.zig", "no_such_name"));
    try expectEqual(entities_before, session.world.entityCount());
    const held = heightOf(session, buoy);
    try ops.step(1);
    try expect(heightOf(session, buoy) != held); // the loaded build still plays

    // ─── Reshaped: reloaded in place, the world carried across ───────────
    const with_lift = try native_build_tests.edited(allocator, native_build_tests.example_source, "    enabled: bool = true,\n", "    enabled: bool = true,\n    lift: f32 = 0.25,\n");
    defer allocator.free(with_lift);
    const reshaped = try native_build_tests.edited(allocator, with_lift, "        .{ .name = \"enabled\",", "        .{ .name = \"lift\", .field_type = .float, .tooltip = \"Unused.\" },\n        .{ .name = \"enabled\",");
    defer allocator.free(reshaped);
    try project.writeSource(reshaped);
    {
        const reloaded = try ops.buildNative(allocator, .{});
        defer Session.freeNativeBuildResult(allocator, reloaded);
        try expect(reloaded.ok and reloaded.compiled and reloaded.reloaded);
        try expectEqual(@as(usize, 0), errorsIn(reloaded.diagnostics));
        try expectEqual(@as(usize, 5), reloaded.components[0].fields.len);
    }
    try expectEqual(entities_before, session.world.entityCount());
    const carried = try ops.getEntity(allocator, buoy);
    defer Session.freeEntityDetail(allocator, carried);
    try expect(std.mem.indexOf(u8, carried.components_json, "\"lift\"") != null);
    try expect(std.mem.indexOf(u8, carried.components_json, "0.75") != null);
    const fresh = try ops.check(allocator);
    defer Session.freeCheckResult(allocator, fresh);
    try expect(fresh.ok);

    // ─── Stop: the play snapshot (written before the reshape) restores ───
    try ops.setPlayState(.stopped);
    try std.testing.expectApproxEqAbs(@as(f32, 1), heightOf(session, try findEntity(session, allocator, "Buoy")), 0.0001);
    const stopped = try ops.getEntity(allocator, try findEntity(session, allocator, "Buoy"));
    defer Session.freeEntityDetail(allocator, stopped);
    try expect(std.mem.indexOf(u8, stopped.components_json, "\"lift\"") != null);

    session.deinit();
    session_open = false;
}

test "an agent's replay never builds an edited src/: its second session runs the library the person loaded" {
    // D30 (7): `replay` is an auto-approved tool, and it opens a SECOND
    // session. Were that session to build src/ like a host a person opened,
    // an agent could edit src/ and have it compiled and run by replaying.
    const allocator = std.testing.allocator;
    var project = try NativeProject.init();
    defer project.deinit();
    const session = try project.open();
    defer session.deinit();
    const ops = session.ops();
    _ = try ops.spawn(.{ .name = "Buoy", .components_json = "{\"Transform\":{\"position\":[0,1,0]},\"Wobble\":{\"amplitude\":0.75}}" });
    try ops.saveScene("scenes/main.json");
    try session.project.writeFile("replays/wobble.replay",
        \\{"zigame_replay":1,"scene":"scenes/main.json","seed":1}
        \\{"frame":20}
    );
    const before = try ops.replay(allocator, .{ .path = "replays/wobble.replay" });
    defer Session.freeReplayResult(allocator, before);

    // The agent's edit: the same struct, a system that moves twice as far.
    // Nobody has asked for a build.
    const doubled = try native_build_tests.edited(allocator, native_build_tests.example_source, "* state.amplitude;", "* state.amplitude * 2;");
    defer allocator.free(doubled);
    try project.writeSource(doubled);
    const after = try ops.replay(allocator, .{ .path = "replays/wobble.replay" });
    defer Session.freeReplayResult(allocator, after);
    try expectEqual(before.final_digest, after.final_digest);
    // …and the person's build is what changes it.
    const built = try ops.buildNative(allocator, .{});
    defer Session.freeNativeBuildResult(allocator, built);
    try expect(built.reloaded);
    const rebuilt = try ops.replay(allocator, .{ .path = "replays/wobble.replay" });
    defer Session.freeReplayResult(allocator, rebuilt);
    try expect(rebuilt.final_digest != before.final_digest);
}

test "a rebuild while playing that drops a field, then a whole component, still lets Stop put the scene back" {
    // The play snapshot was written with the OLD layout; a field or a
    // component the new build no longer has would make it unreadable, and
    // Stop with it.
    const allocator = std.testing.allocator;
    var project = try NativeProject.init();
    defer project.deinit();
    const session = try project.open();
    defer session.deinit();
    const ops = session.ops();
    const buoy = try ops.spawn(.{ .name = "Buoy", .components_json = "{\"Transform\":{\"position\":[0,1,0]},\"Wobble\":{\"amplitude\":0.75}}" });

    // ─── A field dropped while playing ───────────────────────────────────
    try ops.setPlayState(.playing);
    try ops.step(5);
    const without_field = try native_build_tests.edited(allocator, native_build_tests.example_source, "    frequency: f32 = 1.0,\n", "");
    defer allocator.free(without_field);
    const no_descriptor = try native_build_tests.edited(allocator, without_field, "        .{ .name = \"frequency\", .display_name = \"Frequency\", .field_type = .float, .min = 0, .max = 60, .speed = 0.01, .tooltip = \"Round trips per second.\" },\n", "");
    defer allocator.free(no_descriptor);
    const no_use = try native_build_tests.edited(allocator, no_descriptor, "state.elapsed * state.frequency * std.math.tau", "state.elapsed * std.math.tau");
    defer allocator.free(no_use);
    try project.writeSource(no_use);
    {
        const reloaded = try ops.buildNative(allocator, .{});
        defer Session.freeNativeBuildResult(allocator, reloaded);
        try expect(reloaded.reloaded);
    }
    try ops.setPlayState(.stopped);
    try std.testing.expectApproxEqAbs(@as(f32, 1), heightOf(session, buoy), 0.0001);
    {
        const detail = try ops.getEntity(allocator, buoy);
        defer Session.freeEntityDetail(allocator, detail);
        try expect(std.mem.indexOf(u8, detail.components_json, "\"Wobble\"") != null);
        try expect(std.mem.indexOf(u8, detail.components_json, "frequency") == null);
        try expect(std.mem.indexOf(u8, detail.components_json, "0.75") != null);
    }

    // ─── A whole component dropped while playing ─────────────────────────
    try ops.setPlayState(.playing);
    try ops.step(5);
    const no_components = try native_build_tests.edited(allocator, no_use, "pub const components = .{Wobble};", "pub const components = .{};");
    defer allocator.free(no_components);
    const nothing = try native_build_tests.edited(allocator, no_components, "pub const systems = .{zigame.system(\"wobble\", wobble)};", "pub const systems = .{};");
    defer allocator.free(nothing);
    try project.writeSource(nothing);
    {
        const reloaded = try ops.buildNative(allocator, .{});
        defer Session.freeNativeBuildResult(allocator, reloaded);
        try expect(reloaded.reloaded);
        try expectEqual(@as(usize, 0), reloaded.components.len);
    }
    try ops.setPlayState(.stopped);
    try std.testing.expectApproxEqAbs(@as(f32, 1), heightOf(session, buoy), 0.0001);
    const detail = try ops.getEntity(allocator, buoy);
    defer Session.freeEntityDetail(allocator, detail);
    try expect(std.mem.indexOf(u8, detail.components_json, "\"Wobble\"") == null);
}

test "a project without native code opens exactly as before, and build_native says there is none" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "plain" });
    defer allocator.free(root);
    var project = try project_mod.Project.createWithOptions(allocator, root, "empty", "plain", .{ .git = false });
    project.deinit();
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try expect(session.native == null);
    try expectEqual(components.builtin_metas.len, session.registry.count());
    const built = try session.ops().buildNative(allocator, .{});
    defer Session.freeNativeBuildResult(allocator, built);
    try expect(!built.present and !built.ok);
    // The native tier left nothing behind in a project that never asked.
    tmp.dir.access(std.testing.io, "plain/.zigame/native", .{}) catch return;
    return error.NativeFolderWritten;
}

test "a src/root.zig that appears while the session is open is noticed, not built, until someone asks" {
    const allocator = std.testing.allocator;
    var project = try NativeProject.init();
    defer project.deinit();
    // Opened BEFORE the source exists: remove it, open, then put it back.
    try project.tmp.dir.deleteFile(std.testing.io, "wobbly/src/root.zig");
    const session = try project.open();
    defer session.deinit();
    try expect(session.native == null);
    try project.writeSource(native_build_tests.example_source);
    native_ops.onSourceChanged(session, "src/root.zig", .created);
    try expect(session.native != null);
    try expect(session.registry.getMetaByName("Wobble") == null); // nothing built
    const built = try session.ops().buildNative(allocator, .{});
    defer Session.freeNativeBuildResult(allocator, built);
    try expect(built.ok);
    try expect(session.registry.getMetaByName("Wobble") != null);
}

/// A project as the release before the engine had a `Team` and a `Room` saved
/// it: both are its own, and a system and a script work with them.
const old_scene = @embedFile("../native/example/old_names/main.json");
/// The digest of its world after one second, in that release.
const old_digest: u64 = 0x25904ddf30339166;

test "a project whose own code has a Team from before the engine's plays, saves and opens again as it did" {
    const allocator = std.testing.allocator;
    var project = try NativeProject.init();
    defer project.deinit();
    try project.writeSource(@embedFile("../native/example/old_names/root.zig"));
    try project.tmp.dir.createDirPath(std.testing.io, "wobbly/scripts");
    try project.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "wobbly/scripts/herald.lua", .data = @embedFile("../native/example/old_names/herald.lua") });
    try project.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "wobbly/scenes/main.json", .data = old_scene });
    // The template's own play test is about an empty scene.
    try project.tmp.dir.deleteTree(std.testing.io, "wobbly/tests");

    const session = try project.open();
    defer session.deinit();
    const ops = session.ops();
    // Nothing is wrong with it; one line for each name says what to do about it.
    const report = try ops.check(allocator);
    defer Session.freeCheckResult(allocator, report);
    for (report.diagnostics) |item| if (item.severity != .info) std.debug.print("{s}: {s}\n", .{ item.path orelse "", item.message });
    try expect(report.ok);
    for ([_][]const u8{ "\"Team\"", "\"Room\"" }) |name| try expect(hasDiagnostic(report.diagnostics, .info, "src/root.zig", name));

    try ops.setPlayState(.playing);
    try ops.step(60);
    try expectEqual(old_digest, session.stateDigest());
    try ops.setPlayState(.stopped);

    // Saved with one number changed, the file differs in that number alone.
    const squire = try findEntity(session, allocator, "Squire");
    try ops.setComponent(.{ .entity = squire, .component = "Team", .fields_json = "{\"side\":1}" });
    try ops.saveScene("scenes/main.json");
    const saved = try session.project.readFile(allocator, "scenes/main.json", 1 << 20);
    defer allocator.free(saved);
    const at = std.mem.lastIndexOf(u8, old_scene, "\"side\": 2").?;
    const wanted = try std.mem.concat(allocator, u8, &.{ old_scene[0..at], "\"side\": 1", old_scene[at + 9 ..] });
    defer allocator.free(wanted);
    try expectEqualStrings(wanted, saved);

    const again = try project.open();
    defer again.deinit();
    const side = try again.ops().eval(allocator, .{ .source = "Squire.Team.side + Knight.Team.side * 10 + Herald.Room.number * 100" });
    defer Session.freeEvalResult(allocator, side);
    try expectEqualStrings("", side.err);
    try expectEqualStrings("721", side.value);
}
