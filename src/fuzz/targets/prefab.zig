//! Fuzz targets: the prefab passes (`scene/prefab.zig`) — a scene holding
//! instances (`prefab_scene`), and a prefab FILE instanced by a fixed scene
//! (`prefab_file`). Whatever loads is collapsed, expanded and collapsed again.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const prefab = @import("../../scene/prefab.zig");
const world_mod = @import("../../ecs/world.zig");
const digest = @import("../../harness/digest.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const World = world_mod.World;

/// The prefab files the prefab targets can name.
const prefab_files = [_]struct { path: []const u8, text: []const u8 }{
    .{ .path = "prefabs/crate.json", .text =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Crate","parent":null,"components":{"Transform":{"position":[0,0,0]},"MeshRenderer":{"mesh":"cube","material":"orange"},"Tag":{"value":"crate"}}},
    \\{"id":1,"name":"Lid","parent":0,"components":{"Transform":{"position":[0,0.5,0]},"MeshRenderer":{"mesh":"plane","material":"red"}}},
    \\{"id":2,"name":"Light","parent":0,"components":{"Transform":{"position":[0,1,0]},"Light":{"kind":"point","intensity":2}}}]}
    },
    .{ .path = "prefabs/stack.json", .text =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Stack","parent":null,"components":{"Transform":{}}},
    \\{"id":1,"name":"Bottom","parent":0,"prefab":"prefabs/crate.json","components":{"Transform":{"position":[0,0,0]}}},
    \\{"id":5,"name":"Top","parent":0,"prefab":{"source":"prefabs/crate.json","ids":{"0":5,"1":6,"2":null},"overrides":{"1":{"components":{"MeshRenderer":{"material":"blue"}}}}},"components":{"Transform":{"position":[0,1,0]}}}]}
    },
    .{ .path = "prefabs/loop.json", .text =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Loop","parent":null,"components":{"Transform":{}}},
    \\{"id":1,"name":"Again","parent":0,"prefab":"prefabs/loop.json","components":{}}]}
    },
};

/// Prefab texts by path; `fuzzed` answers for `prefabs/fuzzed.json`.
const PrefabFiles = struct {
    fuzzed: ?[]const u8 = null,

    fn read(context: *anyopaque, allocator: Allocator, path: []const u8) anyerror![]u8 {
        const self: *PrefabFiles = @ptrCast(@alignCast(context));
        if (self.fuzzed) |text| {
            if (std.mem.eql(u8, path, "prefabs/fuzzed.json")) return allocator.dupe(u8, text);
        }
        for (prefab_files) |file| {
            if (std.mem.eql(u8, file.path, path)) return allocator.dupe(u8, file.text);
        }
        return error.FileNotFound;
    }
};

/// A scene file holding prefab instances (`scene/prefab.zig`): every entry
/// expanded on load, collapsed again on save.
pub const scene_target = Target{
    .name = "prefab_scene",
    .format = .json,
    .run = runPrefabScene,
    .dictionary = &(common.scene_dictionary ++ [_][]const u8{ "prefabs/crate.json", "prefabs/stack.json", "prefabs/loop.json", "prefabs/none.json" }),
};

fn runPrefabScene(allocator: Allocator, input: []const u8) anyerror!void {
    var files = PrefabFiles{};
    return loadPrefabDocument(allocator, &files, input);
}

/// A prefab FILE (`prefabs/*.json`), instanced twice by a fixed scene — one
/// plain, one with overrides and a deleted member.
pub const file_target = Target{
    .name = "prefab_file",
    .format = .json,
    .run = runPrefabFile,
    .dictionary = &(common.scene_dictionary ++ [_][]const u8{ "prefabs/crate.json", "prefabs/fuzzed.json" }),
};

const prefab_file_scene =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,8]},"Camera":{}}},
    \\{"id":10,"name":"A","parent":null,"prefab":"prefabs/fuzzed.json","components":{"Transform":{"position":[1,0,0]}}},
    \\{"id":20,"name":"B","parent":null,"prefab":{"source":"prefabs/fuzzed.json","ids":{"0":20,"1":null},"overrides":{"2":{"name":"Renamed","components":{"Transform":{"position":[0,3,0]}}}}},"components":{}}]}
;

fn runPrefabFile(allocator: Allocator, input: []const u8) anyerror!void {
    var files = PrefabFiles{ .fuzzed = input };
    return loadPrefabDocument(allocator, &files, prefab_file_scene);
}

fn loadPrefabDocument(allocator: Allocator, files: *PrefabFiles, text: []const u8) anyerror!void {
    var registry = try common.builtinRegistry(allocator);
    defer registry.deinit();
    var library = prefab.Library.init(allocator, &registry, .{ .ctx = files, .read = PrefabFiles.read });
    defer library.deinit();
    var notes = prefab.Notes.init(allocator);
    defer notes.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    var diag = prefab.Diag{};
    try prefab.loadText(&library, &world, text, &diag, &notes);

    // Collapse, expand again, collapse again: the same bytes and the same state.
    const first = try prefab.writeDocument(allocator, &library, &world, &notes);
    defer allocator.free(first);
    var again = World.init(allocator);
    defer again.deinit();
    prefab.loadText(&library, &again, first, &diag, &notes) catch |err| {
        if (err == error.OutOfMemory) return err;
        std.debug.print("\nfuzz oracle: prefab: {s}\n", .{diag.message()});
        return common.oracleRefused("prefab: the engine does not load the scene it wrote", first, err);
    };
    const second = try prefab.writeDocument(allocator, &library, &again, &notes);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("prefab: collapsing the re-expanded scene wrote different bytes", first, second);
    if (digest.worldDigest(&world, &registry) != digest.worldDigest(&again, &registry)) {
        return common.oracle("prefab: the re-expanded world's state digest differs", first, second);
    }
}
