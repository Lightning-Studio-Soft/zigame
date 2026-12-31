//! Every field through which the world renderer, or what draws a game's screens, keeps a texture or a
//! buffer is named in the list of what the card holds (`held_memory.zig`). The compiler finds the
//! fields, so there is no list of them to keep, and nothing is drawn.
//!
//! It counts names and doesn't read what is done with them: a field slips through when the list has its
//! name oftener than it needs, for something else. `held_memory_tests.zig` counts what a scene really
//! makes, and knows only what is in its scenes.
const std = @import("std");
const wgpu = @import("wgpu");
const FramePast = @import("frame_past.zig").FramePast;
const HudOverlay = @import("hud_dvui.zig").HudOverlay;
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;

/// Structs, or files, that point at what others keep and keep nothing themselves.
const pointing = [_][]const u8{
    // What a frame draws, and what it is sorted, culled and moved by.
    "forward_pipeline.DrawCommand",
    "forward_pipeline.IndirectDraw",
    "forward_pipeline.RainMap",
    "world_instances.PendingDraw",
    "world_instances.PendingOpaque",
    "layered_pipeline.LayerTextures",
    "surface_pipeline.WearMaps",
    "kept_draws.",
    "kept_models.",
    "world_kept.Recorder",
    "shadow_cull.Work",
    "shadow_cull.Lot",
    "velocity_pass.Item",
    "world_decals.",
    "morph_pass.Dispatch",
    "morph_pass.Groups",
    // What a thing or a view looks like.
    "world_materials.ResolvedMaterial",
    "world_surface.",
    "height_window.",
    "light_picture.Now",
    "path_tracer.Sky",
    "path_tracer.Picture",
    "effects_air.Wanted",
    "light_behind.Pass",
    // A texture on its way is told with its file (`Streamed.arriving`).
    "texture_stream.",
    // What the painter of the screens has set last.
    "wgpu.Bound",
};

/// Single fields that need no name of their own, and why.
const elsewhere = [_]struct { []const u8, []const u8 }{
    .{ "air.SkyPasses.group_buffer", "the frame's own numbers, to see whether they are another buffer" },
    .{ "clouds.Pipelines.scene_buffer", "the same" },
    .{ "world_shadows.Maps.listed_in", "the instances', to see whether they moved" },
    .{ "bounced_light.BouncedLight.used", "one of the other fields" },
    .{ "kept_hide.Hider.sent", "one of its slots" },
    .{ "passes.PassTimers.recording", "one of its readbacks" },
    .{ "light_picture.LightPicture.counted", "a test's own" },
    .{ "forward_pipeline.MeshBuffer.levels", "`allLevels`" },
    .{ "forward_pipeline.MeshBuffer.previous_vertex_buffer", "`world_motion.KeptShape`'s" },
    .{ "forward_pipeline.MeshBuffer.rest_positions", "the `rest` of a `MorphBuffer`" },
    .{ "world_skinning.MorphBuffer.view", "its own `buffer` and the model's" },
    .{ "world_water.Looks.under", "a `WaterMesh`'s" },
    .{ "world_effects.WorldEffects.renderer", "the world renderer itself" },
    .{ "hud_dvui.HudOverlay.photos", "the world renderer's `assets`" },
    // Tens of megabytes, but for the moment a worker still has a part of it.
    .{ "light_behind.Behind.leaving", "gone within a second" },
};

/// The list's source, and what it asks other files for.
const told = [_]struct { []const u8, ?[]const u8 }{
    .{ @embedFile("held_memory.zig"), null },
    .{ @embedFile("air.zig"), "pub fn held(" },
    .{ @embedFile("clouds.zig"), "pub fn held(" },
    .{ @embedFile("downfall.zig"), "pub fn held(" },
    .{ @embedFile("water_below.zig"), "pub fn buffers(" },
    .{ @embedFile("air_seen.zig"), "pub fn textures(" },
    .{ @embedFile("bounced_light.zig"), "pub fn fields(" },
    .{ @embedFile("../assets/cache.zig"), "pub fn textureMaps(" },
};

/// A struct as the compiler tells it: its fields that are structs, textures or buffers themselves.
const Node = struct { name: []const u8, is_handle: bool, fields: []const Edge };
const Edge = struct { name: []const u8, to: *const Node };

fn NodeOf(comptime T: type) type {
    return struct {
        const node: Node = .{ .name = short(T), .is_handle = isHandle(T), .fields = fieldsOf(T) };
    };
}

fn isHandle(comptime T: type) bool {
    return T == wgpu.WGPUTexture or T == wgpu.WGPUBuffer;
}

/// `gpu.light_picture.Held` without the folder.
fn short(comptime T: type) []const u8 {
    const whole = @typeName(T);
    return if (std.mem.startsWith(u8, whole, "gpu.")) whole["gpu.".len..] else whole;
}

fn fieldsOf(comptime T: type) []const Edge {
    if (isHandle(T)) return &.{};
    // The design system's own window. What it draws with is the overlay's `renderer`.
    if (T == @FieldType(HudOverlay, "win") or T == @FieldType(HudOverlay, "platform")) return &.{};
    @setEvalBranchQuota(20_000);
    const names, const types = switch (@typeInfo(T)) {
        inline .@"struct", .@"union" => |shape| .{ shape.field_names, shape.field_types },
        else => unreachable,
    };
    var found: [names.len]Edge = undefined;
    var count: usize = 0;
    for (names, types) |name, F| if (kept(F)) |to| {
        found[count] = .{ .name = name, .to = &NodeOf(to).node };
        count += 1;
    };
    const all = found[0..count].*;
    return &all;
}

/// What a field is of, without its optionals, arrays, lists and maps. Null: nothing that keeps, as
/// behind a pointer to something constant.
fn kept(comptime T: type) ?type {
    if (isHandle(T)) return T;
    return switch (@typeInfo(T)) {
        .optional => |of| kept(of.child),
        .array => |of| kept(of.child),
        .pointer => |to| if (to.attrs.@"const" or @typeInfo(to.child) == .@"opaque" or @typeInfo(to.child) == .@"fn") null else kept(to.child),
        .@"struct" => if (@hasDecl(T, "KV")) kept(@FieldType(T.KV, "value")) else if (@hasField(T, "items") and @hasField(T, "capacity")) kept(@FieldType(T, "items")) else T,
        .@"union" => T,
        else => null,
    };
}

fn isPointing(name: []const u8) bool {
    for (pointing) |one| if (std.mem.startsWith(u8, name, one)) return true;
    return false;
}

/// What draws the world, and what draws a game's screens over it.
const roots = [_]*const Node{ &NodeOf(WorldRenderer).node, &NodeOf(HudOverlay).node };

const Field = struct { of: []const u8, name: []const u8 };

/// Every field, from the `roots` on, that leads to a texture or a buffer however far down.
fn everyKeeping(arena: std.mem.Allocator) ![]const Field {
    // Whether each struct leads to one.
    var leads: std.AutoArrayHashMapUnmanaged(*const Node, bool) = .empty;
    for (roots) |root| try leads.put(arena, root, false);
    var next: usize = 0;
    while (next < leads.count()) : (next += 1) {
        for (leads.keys()[next].fields) |field| {
            if (!isPointing(field.to.name)) _ = try leads.getOrPutValue(arena, field.to, field.to.is_handle);
        }
    }
    var more = true;
    while (more) {
        more = false;
        for (leads.keys(), leads.values()) |node, *does| {
            if (does.*) continue;
            for (node.fields) |field| does.* = does.* or (leads.get(field.to) orelse false);
            more = more or does.*;
        }
    }
    var found: std.ArrayList(Field) = .empty;
    for (leads.keys()) |node| for (node.fields) |field| {
        if (!(leads.get(field.to) orelse false)) continue;
        // The window's line of frames and the other one are told by the same words (`Line.of`).
        if (node == &NodeOf(FramePast).node and isOfRenderer(field.name)) continue;
        try found.append(arena, .{ .of = node.name, .name = field.name });
    };
    return found.items;
}

fn isOfRenderer(name: []const u8) bool {
    for (NodeOf(WorldRenderer).node.fields) |field| if (std.mem.eql(u8, field.name, name)) return true;
    return false;
}

/// How often `.name` is written in what tells the list.
fn timesNamed(name: []const u8) usize {
    var times: usize = 0;
    for (told) |source| {
        const text = if (source[1]) |begin| text: {
            const from = std.mem.indexOf(u8, source[0], begin) orelse return 0;
            break :text source[0][from..std.mem.indexOfPos(u8, source[0], from, "\n    }\n").?];
        } else source[0];
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const code = line[0 .. std.mem.indexOf(u8, line, "//") orelse line.len];
            var words = std.mem.tokenizeAny(u8, code, " ,;:(){}[]&*?=+-|\"");
            while (words.next()) |word| {
                // `.about = .{ .texture = ...` and `.kind = .textures` name what is told, not what the renderer has.
                const at = words.index - word.len;
                if (word[0] == '.' and (at == 0 or std.mem.indexOfScalar(u8, "])?*", code[at - 1]) == null)) continue;
                var parts = std.mem.splitScalar(u8, word, '.');
                _ = parts.next();
                while (parts.next()) |part| times += @intFromBool(std.mem.eql(u8, part, name));
            }
        }
    }
    return times;
}

fn isElsewhere(field: Field) bool {
    for (elsewhere) |one| if (one[0].len == field.of.len + 1 + field.name.len and std.mem.startsWith(u8, one[0], field.of) and std.mem.endsWith(u8, one[0], field.name)) return true;
    return false;
}

test "every field through which the renderer keeps a texture or a buffer is named in the list of what the card holds" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const keeping = try everyKeeping(arena.allocator());
    try std.testing.expect(keeping.len > 300);
    var missing: usize = 0;
    next: for (keeping, 0..) |field, index| {
        if (isElsewhere(field)) continue;
        for (keeping[0..index]) |before| if (std.mem.eql(u8, before.name, field.name) and !isElsewhere(before)) continue :next;
        // Several structs can have a field of that name: each needs its own mention.
        var keepers: usize = 0;
        for (keeping[index..]) |other| keepers += @intFromBool(std.mem.eql(u8, other.name, field.name) and !isElsewhere(other));
        const named = timesNamed(field.name);
        if (named >= keepers) continue;
        missing += 1;
        std.debug.print("named in the list of what the card holds: {d} of the {d} fields `{s}` that lead to a texture or a buffer\n", .{ named, keepers, field.name });
        for (keeping[index..]) |other| if (std.mem.eql(u8, other.name, field.name) and !isElsewhere(other)) std.debug.print("  {s}.{s}\n", .{ other.of, other.name });
    }
    if (missing != 0) std.debug.print("name each in gpu/held_memory.zig (`parts`, or `grounds` for what is made for an entity), or in `elsewhere` here when somebody else keeps it\n", .{});
    try std.testing.expectEqual(0, missing);
}

test "nothing is excused that the renderer doesn't have" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const keeping = try everyKeeping(arena.allocator());
    for (elsewhere) |one| {
        for (keeping) |field| {
            if (isElsewhere(field) and std.mem.startsWith(u8, one[0], field.of) and std.mem.endsWith(u8, one[0], field.name)) break;
        } else {
            std.debug.print("{s} is no field that leads to a texture or a buffer any more: take it out of `elsewhere`\n", .{one[0]});
            return error.NoSuchField;
        }
    }
}
