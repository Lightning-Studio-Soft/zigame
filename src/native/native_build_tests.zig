//! The native tier with the real compiler: the engine's example
//! project (`example/root.zig`, the `Wobble` component) written into a fresh
//! folder, built by the pinned Zig into a shared library, loaded, ticked,
//! broken, fixed, reshaped and made to panic — through the same `Native` every
//! host uses. The compiler is the one this test binary was built with
//! (`native_build.zig_exe`), so the suite needs nothing installed.
const std = @import("std");
const native = @import("native.zig");
const compiler = native.compiler;
const registry_mod = @import("../ecs/component_registry.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const field_access = @import("../ecs/field_access.zig");
const digest = @import("../harness/digest.zig");
const api = @import("../ops/api.zig");
const Transform = @import("../math/transform.zig").Transform;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const ComponentRegistry = registry_mod.ComponentRegistry;
const World = world_mod.World;

/// The example's `src/root.zig`, as a project carries it.
pub const example_source = @embedFile("example/root.zig");

/// A throwaway project folder holding one `src/root.zig`.
pub const SourceProject = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    pub fn init(source: []const u8) !SourceProject {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "proj/src");
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(std.testing.allocator, &.{ buffer[0..len], "proj" });
        var project: SourceProject = .{ .tmp = tmp, .root = root };
        try project.write(source);
        return project;
    }

    pub fn write(self: *SourceProject, source: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "proj/src/root.zig", .data = source });
    }

    pub fn deinit(self: *SourceProject) void {
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// `source` with `needle` replaced by `replacement` (exactly once).
pub fn edited(allocator: std.mem.Allocator, source: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    const at = std.mem.indexOf(u8, source, needle) orelse return error.NeedleMissing;
    if (std.mem.indexOfPos(u8, source, at + 1, needle) != null) return error.NeedleTwice;
    return std.mem.concat(allocator, u8, &.{ source[0..at], replacement, source[at + needle.len ..] });
}

/// The 1-based line `needle` starts on.
fn lineOf(source: []const u8, needle: []const u8) u32 {
    const at = std.mem.indexOf(u8, source, needle).?;
    return @intCast(std.mem.count(u8, source[0..at], "\n") + 1);
}

const Rig = struct {
    registry: ComponentRegistry,
    world: World,
    native: *native.Native,
    frame: u64 = 0,

    fn init(root: []const u8) !*Rig {
        const allocator = std.testing.allocator;
        const rig = try allocator.create(Rig);
        errdefer allocator.destroy(rig);
        rig.* = .{
            .registry = ComponentRegistry.init(allocator),
            .world = World.init(allocator),
            .native = (try native.Native.create(allocator, std.testing.io, root, .build)) orelse return error.NoNativeCode,
        };
        try components.registerBuiltins(&rig.registry);
        rig.native.start(&rig.registry);
        return rig;
    }

    fn deinit(rig: *Rig) void {
        rig.native.destroy();
        rig.world.deinit();
        rig.registry.deinit();
        std.testing.allocator.destroy(rig);
    }

    fn step(rig: *Rig, frames: usize) void {
        for (0..frames) |_| {
            rig.native.tick(.{ .world = &rig.world, .registry = &rig.registry, .frame = rig.frame, .dt = 1.0 / 60.0, .time = @as(f64, @floatFromInt(rig.frame)) / 60.0 });
            rig.frame += 1;
        }
    }

    fn wobble(rig: *Rig) *const registry_mod.ComponentMeta {
        return rig.registry.getMetaByName("Wobble").?;
    }

    fn spawn(rig: *Rig, height: f32) !world_mod.Entity {
        const entity = try rig.world.createEntity();
        try rig.world.setComponent(entity, Transform, .{ .position = .{ 0, height, 0, 0 } });
        _ = try rig.world.ensureComponentByMeta(entity, rig.wobble());
        return entity;
    }

    fn set(rig: *Rig, entity: world_mod.Entity, field: []const u8, value: f64) void {
        const meta = rig.wobble();
        field_access.writeFloat(rig.world.getComponentByMetaMut(entity, meta).?, meta.field(field).?, value);
    }

    fn get(rig: *Rig, entity: world_mod.Entity, field: []const u8) f64 {
        const meta = rig.wobble();
        return field_access.readFloat(rig.world.getComponentByMeta(entity, meta).?, meta.field(field).?);
    }

    fn y(rig: *Rig, entity: world_mod.Entity) f32 {
        return rig.world.getComponent(entity, Transform).?.position[1];
    }

    fn errors(rig: *Rig) usize {
        var count: usize = 0;
        for (rig.native.build_diagnostics) |item| {
            if (item.severity == .err) count += 1;
        }
        return count;
    }
};

test "the pinned Zig builds a project's src/, the registry sees Wobble, its system moves the world, and a broken, reshaped or panicking src/ never costs the world" {
    const allocator = std.testing.allocator;
    var project = try SourceProject.init(example_source);
    defer project.deinit();

    // ─── Build and load ───────────────────────────────────────────────────
    var rig = try Rig.init(project.root);
    defer rig.deinit();
    if (rig.errors() > 0) {
        for (rig.native.build_diagnostics) |item| std.debug.print("{s}:{?d}: {s}\n", .{ item.path orelse "", item.line, item.message });
        return error.BuildFailed;
    }
    try expect(rig.native.last_rebuilt);
    try expect(rig.native.lib != null);
    const meta = rig.wobble();
    try expectEqual(components.builtin_metas.len + 1, rig.registry.count());
    try expectEqualStrings("Motion", meta.category);
    try expectEqual(@as(usize, 4), meta.fields.len);
    for ([_][]const u8{ "amplitude", "frequency", "axis", "enabled" }, meta.fields) |want, got| try expectEqualStrings(want, got.name);
    try expectEqual(@as(f64, 0.5), field_access.readFloat(meta.default_bytes.?.ptr, meta.field("amplitude").?));
    try expectEqual(@as(f64, 100), meta.field("amplitude").?.max);

    // ─── The system, in the fixed step ────────────────────────────────────
    const buoy = try rig.spawn(1);
    rig.step(15); // a quarter period at 1 Hz: up by the amplitude
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), rig.y(buoy), 0.001);

    // ─── A second session on the same source: no compile, same library ───
    {
        var again = try Rig.init(project.root);
        defer again.deinit();
        try expect(!again.native.last_rebuilt);
        try expectEqual(rig.native.build_hash, again.native.build_hash);
        const other = try again.spawn(1);
        again.step(15);
        try expectEqual(rig.y(buoy), again.y(other));
        try expectEqual(digest.entityDigest(&rig.world, &rig.registry, buoy), digest.entityDigest(&again.world, &again.registry, other));
    }

    // ─── Broken: a diagnostic, and the loaded library stays ──────────────
    const broken_line = "        state.elapsed += ctx.dt();";
    const broken = try edited(allocator, example_source, broken_line, "        state.elapsed += ctx.dt() + no_such_name;");
    defer allocator.free(broken);
    try project.write(broken);
    rig.native.noteSourceChanged();
    try expect(rig.native.stale);
    const failed = try rig.native.rebuild(&rig.world, &rig.registry, false);
    try expect(failed.compiled and !failed.reloaded);
    try expect(rig.native.buildFailed());
    const first = rig.native.build_diagnostics[0];
    try expectEqual(api.Severity.err, first.severity);
    try expectEqualStrings("src/root.zig", first.path.?);
    try expectEqual(lineOf(example_source, broken_line), first.line.?);
    try expect(std.mem.indexOf(u8, first.message, "no_such_name") != null);
    const held = rig.y(buoy);
    rig.step(1);
    try expect(rig.y(buoy) != held); // still wobbling on the old library

    // ─── Fixed and reshaped: the world is carried across ─────────────────
    rig.set(buoy, "amplitude", 0.75);
    const with_lift = try edited(allocator, example_source, "    enabled: bool = true,\n", "    enabled: bool = true,\n    lift: f32 = 0.25,\n");
    defer allocator.free(with_lift);
    const reshaped = try edited(allocator, with_lift, "        .{ .name = \"enabled\",", "        .{ .name = \"lift\", .field_type = .float, .tooltip = \"Unused.\" },\n        .{ .name = \"enabled\",");
    defer allocator.free(reshaped);
    try project.write(reshaped);
    const old_id = rig.wobble().type_id;
    const transform_before = rig.world.getComponent(buoy, Transform).?.position;
    const swapped = try rig.native.rebuild(&rig.world, &rig.registry, false);
    try expect(swapped.compiled and swapped.reloaded);
    try expectEqual(@as(usize, 0), rig.errors());
    try expect(!rig.native.stale);
    try expect(rig.wobble().type_id != old_id);
    try expect(rig.wobble().field("lift") != null);
    try expectEqual(@as(f64, 0.75), rig.get(buoy, "amplitude"));
    try expectEqual(@as(f64, 0.25), rig.get(buoy, "lift"));
    try expectEqual(transform_before, rig.world.getComponent(buoy, Transform).?.position);
    try expectEqual(components.builtin_metas.len + 1, rig.registry.count());

    // ─── A panic in native code: the module faults, the process lives ────
    const panicking = try edited(allocator, reshaped, "        state.elapsed += ctx.dt();", "        state.elapsed += ctx.dt();\n        if (state.amplitude > 50) {\n            const table = [_]f32{ 1, 2 };\n            var index: usize = 7;\n            _ = &index;\n            state.elapsed += table[index];\n        }");
    defer allocator.free(panicking);
    try project.write(panicking);
    const same_shape = rig.wobble().type_id;
    const reloaded = try rig.native.rebuild(&rig.world, &rig.registry, false);
    try expect(reloaded.reloaded);
    try expectEqual(same_shape, rig.wobble().type_id); // same struct: every byte kept
    try expectEqual(@as(f64, 0.75), rig.get(buoy, "amplitude"));
    rig.step(2);
    try expect(rig.native.fault == null);
    rig.set(buoy, "amplitude", 60);
    rig.step(3);
    const fault = rig.native.fault orelse return error.NoFault;
    try expectEqualStrings("wobble", fault.system());
    try expect(std.mem.indexOf(u8, fault.message(), "index out of bounds") != null);
    const stopped = rig.y(buoy);
    rig.step(5);
    try expectEqual(stopped, rig.y(buoy));

    // ─── --force: the compiler runs again, and nothing else is thrown away ─
    // (the library that is loaded stays loaded, and so does its folder).
    const compiles = compiler.compileCount();
    const forced = try rig.native.rebuild(&rig.world, &rig.registry, true);
    try expect(forced.compiled and !forced.reloaded);
    try expectEqual(compiles + 1, compiler.compileCount());
    try expect(rig.native.lib != null);
    try std.Io.Dir.cwd().access(std.testing.io, rig.native.library_path.?, .{});
}

test "with no compiler anywhere, a build says which Zig it needs and where it looked, and the project still opens" {
    var project = try SourceProject.init(example_source);
    defer project.deinit();
    const allocator = std.testing.allocator;
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const holder = (try native.Native.create(allocator, std.testing.io, project.root, .build)).?;
    defer holder.destroy();
    holder.search = .{ .explicit = "C:/nowhere/zig.exe", .environment = false, .beside_engine = false, .engine_build = false, .path = false };
    holder.start(&registry);
    try expect(holder.lib == null);
    try expect(holder.buildFailed());
    const message = holder.build_diagnostics[0].message;
    try expect(std.mem.indexOf(u8, message, compiler.pinned_version) != null);
    try expect(std.mem.indexOf(u8, message, "C:/nowhere/zig.exe") != null);
    try expectEqual(components.builtin_metas.len, registry.count());
}

test "the source hash follows every src/ file and nothing else" {
    var project = try SourceProject.init(example_source);
    defer project.deinit();
    const io = std.testing.io;
    const first = try compiler.sourceHash(std.testing.allocator, io, project.root, .host);
    try expectEqual(first, try compiler.sourceHash(std.testing.allocator, io, project.root, .host));
    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/extra.zig", .data = "pub const x = 1;\n" });
    const second = try compiler.sourceHash(std.testing.allocator, io, project.root, .host);
    try expect(second != first);
    try project.tmp.dir.writeFile(io, .{ .sub_path = "proj/src/notes.txt", .data = "not code" });
    try expectEqual(second, try compiler.sourceHash(std.testing.allocator, io, project.root, .host));
    const linux = try compiler.sourceHash(std.testing.allocator, io, project.root, .{ .triple = "x86_64-linux-gnu", .os = .linux, .baseline_cpu = true });
    try expect(linux != second);
}

test "a project without src/root.zig has no native code" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    try expect((try native.Native.create(std.testing.allocator, std.testing.io, buffer[0..len], .build)) == null);
    try expect((try native.Native.create(std.testing.allocator, std.testing.io, buffer[0..len], .prebuilt)) == null);
}

// ─── The compiler that runs (the 2026-09-26 pass) ────────
// `find` answered a bare `zig` for the one on PATH, and `build` runs it with
// the project as the working directory — where Windows looks for a bare name
// FIRST: a `zig.cmd` in a cloned project ran on every native build.

test "a compiler named by a bare name is never run from the project folder" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var project = try SourceProject.init(example_source);
    defer project.deinit();
    try project.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "proj/zig.cmd",
        .data = "@echo off\r\necho planted> \"%~dp0PLANTED-ZIG-RAN\"\r\n",
    });
    const outcome = try compiler.build(.{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .project_root = project.root,
        .compiler = "zig",
        .hash = 0x5eed,
        .force = true,
    });
    defer outcome.deinit(std.testing.allocator);
    try std.testing.expectError(error.FileNotFound, project.tmp.dir.access(std.testing.io, "proj/PLANTED-ZIG-RAN", .{}));
}
