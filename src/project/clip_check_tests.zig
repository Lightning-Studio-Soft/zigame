//! `zigame check` on borrowed clips, through the real `validateProject`: good
//! ones raise nothing, and each way to get one wrong is named with its line.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const figures = @import("../animation/figure_fixture.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

const clips_path = "assets/stocky.glb.clips.json";

const File = struct { path: []const u8, text: []const u8 };
const Said = struct { severity: validate.Severity = .err, line: ?u32 = 1, message: []const u8 };

/// All that `zigame check` says about borrowed clips in a project with the
/// three figures and these files is `said`, file by file as they are called.
fn expectSaid(files: []const File, said: []const Said) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    for ([_]struct { []const u8, *const fn (std.mem.Allocator) anyerror![]u8 }{
        .{ "assets/hero.glb", figures.heroGlb },       .{ "assets/stocky.glb", figures.stockyGlb },
        .{ "assets/strider.glb", figures.striderGlb }, .{ "assets/slow.glb", slowGlb },
    }) |figure| {
        const glb = try figure[1](allocator);
        defer allocator.free(glb);
        try project.writeFile(figure[0], glb);
    }
    for (files) |file| try project.writeFile(file.path, file.text);
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const diagnostics = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    std.mem.sort(validate.Diagnostic, diagnostics, {}, byPath);
    var found: usize = 0;
    for (diagnostics) |diagnostic| {
        if (!std.mem.endsWith(u8, diagnostic.path orelse "", ".clips.json")) continue;
        errdefer std.debug.print("\n[{s}:{?d}: {s}]\n", .{ diagnostic.path.?, diagnostic.line, diagnostic.message });
        try std.testing.expect(found < said.len);
        try std.testing.expectEqualStrings(said[found].message, diagnostic.message);
        try std.testing.expectEqual(said[found].severity, diagnostic.severity);
        try std.testing.expectEqual(said[found].line, diagnostic.line);
        found += 1;
    }
    try std.testing.expectEqual(said.len, found);
}

/// The hero with clips three minutes and more long: every time in them is
/// `slower` times as late.
fn slowGlb(gpa: std.mem.Allocator) anyerror![]u8 {
    const slower = 200;
    const glb = try figures.heroGlb(gpa);
    errdefer gpa.free(glb);
    const json_len = std.mem.readInt(u32, glb[12..16], .little);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, glb[20..][0..json_len], .{});
    defer parsed.deinit();
    const binary = glb[20 + json_len + 8 ..];
    const accessors = parsed.value.object.get("accessors").?.array.items;
    const views = parsed.value.object.get("bufferViews").?.array.items;
    var done: std.AutoHashMapUnmanaged(i64, void) = .empty;
    defer done.deinit(allocator);
    for (parsed.value.object.get("animations").?.array.items) |clip| {
        for (clip.object.get("samplers").?.array.items) |sampler| {
            const input = sampler.object.get("input").?.integer;
            if ((try done.getOrPut(allocator, input)).found_existing) continue;
            const accessor = accessors[@intCast(input)].object;
            const view = views[@intCast(accessor.get("bufferView").?.integer)].object;
            const start: usize = @intCast(if (view.get("byteOffset")) |offset| offset.integer else 0);
            const count: usize = @intCast(accessor.get("count").?.integer);
            for (0..count) |index| {
                const time = binary[start + index * 4 ..][0..4];
                const later = @as(f32, @bitCast(std.mem.readInt(u32, time, .little))) * slower;
                std.mem.writeInt(u32, time, @bitCast(later), .little);
            }
        }
    }
    return glb;
}

fn byPath(_: void, first: validate.Diagnostic, second: validate.Diagnostic) bool {
    return std.mem.lessThan(u8, first.path orelse "", second.path orelse "");
}

test "clip check: clips borrowed as they should be raise nothing" {
    try expectSaid(&.{.{ .path = clips_path, .text = "{\"assets/hero.glb\": {\"clips\": {\"Go\": \"Walk\"}, \"bones\": {\"ball_l\": \"\", \"spine_02\": \"Chest\"}, \"turns\": {\"upperarm_l\": [0, 0, 4]}}}" }}, &.{});
    try expectSaid(&.{.{ .path = clips_path, .text = "{\"assets/hero.glb\": {}}" }}, &.{});
}

test "clip check: a clip, a model or a bone that isn't there is named" {
    try expectSaid(&.{.{ .path = clips_path, .text = "{\n\"assets/nobody.glb\": {},\n\"assets/hero.glb\": {\"clips\": {\n\"Go\": \"Wlak\",\n\"Rest\": \"Idle\"},\n\"bones\": {\"spine_2\": \"Chest\",\n\"head\": \"Hed\"},\n\"turns\": {\"hand_x\": [0, 0, 4]}}}" }}, &.{
        .{ .line = 2, .message = "\"assets/nobody.glb\": there is no such model" },
        .{ .line = 4, .message = "\"Go\" is to be the clip \"Wlak\", which assets/hero.glb does not have (did you mean \"Walk\"?)" },
        .{ .line = 5, .severity = .warn, .message = "\"Rest\" is a clip of assets/stocky.glb too, and that is what plays: give the borrowed one another name" },
        .{ .line = 6, .message = "assets/stocky.glb has no bone \"spine_2\" (did you mean \"spine_02\"?)" },
        .{ .line = 7, .message = "assets/hero.glb has no bone \"Hed\" (did you mean \"Head\"?)" },
        .{ .line = 8, .message = "assets/stocky.glb has no bone \"hand_x\" (did you mean \"hand_l\"?)" },
    });
}

test "clip check: what does something else than it says is a warning" {
    try expectSaid(&.{
        .{ .path = "assets/stocky.glb.poses.json", .text = "{\"poses\": {\"Go\": {\"head\": [0, 10, 0]}}}" },
        .{ .path = clips_path, .text = "{\n\"assets/hero.glb\": {\"clips\": {\"Go\": \"Walk\", \"Amble\": \"Walk\"}},\n\"assets/strider.glb\": {\"clips\": {\"Amble\": \"Walk\"}}}" },
        .{ .path = "assets/strider.glb.clips.json", .text = "{\"assets/hero.glb\": {\"clips\": {\"Stand\": \"Idle\"}}}" },
    }, &.{
        .{ .line = 2, .severity = .warn, .message = "\"Go\" is a pose of assets/stocky.glb too, and that is what plays: give the borrowed one another name" },
        .{ .line = 3, .severity = .warn, .message = "\"Amble\" is borrowed from assets/hero.glb already, and that is what plays: give this one another name" },
        .{ .severity = .warn, .message = "\"assets/hero.glb\" has nothing \"Tail1\" and the bones after it could follow, so they stay as they are at rest: say what they follow in \"bones\", or \"\" when that is right" },
    });
    try expectSaid(&.{.{ .path = "assets/strider.glb.clips.json", .text = "{\"assets/hero.glb\": {\"clips\": {\"Stand\": \"Idle\"}, \"bones\": {\"Tail1\": \"\"}}}" }}, &.{});
}

test "clip check: more than one model has room for is named from where it is left out" {
    // Three minutes each at most: 34 of them fill it.
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try text.writer.writeAll("{\"assets/slow.glb\": {\"clips\": {");
    for (0..40) |index| try text.writer.print("{s}\n\"Go {d}\": \"Crawl\"", .{ if (index == 0) "" else ",", index });
    try text.writer.writeAll("}}}");
    try expectSaid(&.{.{ .path = clips_path, .text = text.written() }}, &.{
        .{ .line = 36, .message = "\"Go 34\" and what comes after it is left out: with skeletons of this size assets/stocky.glb has room for 103 minutes of borrowed clips: borrow only what it plays" },
    });
}

test "clip check: a file nothing can play, or that is broken, says so" {
    try expectSaid(&.{
        .{ .path = "assets/gone.glb.clips.json", .text = "{\"assets/hero.glb\": {}}" },
        .{ .path = "assets/hero.clips.json", .text = "{}" },
        .{ .path = "assets/hero.glb.clips.json", .text = "{\"assets/hero.glb\": {}}" },
        .{ .path = clips_path, .text = "{\n\"assets/hero.glb\": {\"clip\": {}}}" },
    }, &.{
        .{ .line = null, .severity = .warn, .message = "there is no assets/gone.glb to play these" },
        .{ .line = null, .severity = .warn, .message = "borrowed clips go beside the model that plays them and are called after it, like assets/hero.glb.clips.json" },
        .{ .message = "assets/hero.glb has its own clips already: it borrows them of another model" },
        .{ .line = 2, .severity = .warn, .message = "\"assets/hero.glb\" \"clip\" is no key this zigame knows: it is left out (clips, bones, turns, stride, feet and hands are)" },
    });
}
