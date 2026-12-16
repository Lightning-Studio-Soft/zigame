//! **The crowd demo scene** (docs/SCALE.md): a valley floor, a
//! base the swarm walks to, two walls and a gap between them, and one
//! `Crowd` of 100,000 units — the scene the Phase 25 part 1 live drive
//! opens in the editor and captures, and what `demo_tests.zig` opens in a
//! Session to count. It is text: `zig build fixtures -- --crowd <project>`
//! writes it into a project as `scenes/crowd.json` (`writeProject`); nothing
//! here is baked.
const std = @import("std");

/// Units the demo spawns at start.
pub const units: u32 = 100_000;

/// Where `writeProject` puts the scene, project-relative.
pub const scene_path = "scenes/crowd.json";

/// The scene file. The valley is the crowd's region exactly (440 m, centred
/// on the swarm). The camera looks north over it from 130 m up:
/// the swarm starts in the west (left) and flows east through the gap
/// between the walls, round the tower, to the base on the right. The units'
/// `#e0300a` is a linear albedo (a hex material is not an sRGB value), so it
/// reads as a saturated orange on screen.
pub const scene_json = std.fmt.comptimePrint(
    \\{{"zigame_scene":1,"entities":[
    \\{{"id":0,"name":"Camera","parent":null,"components":{{"Transform":{{"position":[5,130,150],"rotation":[-0.3420,0,0,0.9397],"scale":[1,1,1]}},"Camera":{{"mode":"perspective","fov":55,"near":0.1,"far":2000,"active":true}}}}}},
    \\{{"id":1,"name":"Sun","parent":null,"components":{{"Transform":{{"position":[0,50,0],"rotation":[-0.5,0.2,0.1,0.84],"scale":[1,1,1]}},"Light":{{"kind":"directional","color":[1,0.96,0.9,1],"intensity":1.5,"cast_shadows":false}}}}}},
    \\{{"id":2,"name":"Valley","parent":null,"components":{{"Transform":{{"position":[-60,0,0],"scale":[44,1,44]}},"MeshRenderer":{{"mesh":"plane","material":"ground"}}}}}},
    \\{{"id":3,"name":"Base","parent":null,"components":{{"Transform":{{"position":[150,0,0],"scale":[8,6,8]}},"MeshRenderer":{{"mesh":"cylinder","material":"yellow"}},"Tag":{{"value":"base"}}}}}},
    \\{{"id":4,"name":"North Wall","parent":null,"components":{{"Transform":{{"position":[40,1.5,-55],"scale":[3,3,80]}},"MeshRenderer":{{"mesh":"cube","material":"metal"}},"RigidBody":{{"motion":"static"}},"Collider":{{"shape":"box","size":[1.5,1.5,40]}}}}}},
    \\{{"id":5,"name":"South Wall","parent":null,"components":{{"Transform":{{"position":[40,1.5,55],"scale":[3,3,80]}},"MeshRenderer":{{"mesh":"cube","material":"metal"}},"RigidBody":{{"motion":"static"}},"Collider":{{"shape":"box","size":[1.5,1.5,40]}}}}}},
    \\{{"id":6,"name":"Tower","parent":null,"components":{{"Transform":{{"position":[95,2,10],"scale":[12,4,12]}},"MeshRenderer":{{"mesh":"cylinder","material":"red"}},"RigidBody":{{"motion":"static"}},"Collider":{{"shape":"box","size":[6,2,6]}}}}}},
    \\{{"id":7,"name":"Swarm","parent":null,"components":{{"Transform":{{"position":[-60,0,0]}},"Crowd":{{"capacity":{d},"spawn_at_start":{d},"spawn_radius":80,"region_size":440,"cell_size":2,"tick_rate":30,"speed":3,"radius":0.35,"separation":1,"climb_density":6,"climb_height":3,"target_tag":"base","material":"#e0300a","unit_height":0.8}}}}}}
    \\]}}
, .{ units + 20_000, units });

/// Units the million demo simulates; with `million_followers` each, a
/// million are drawn (docs/SCALE.md).
pub const million_units: u32 = 250_000;
/// Visual-only followers per simulated unit in the million demo.
pub const million_followers: u32 = 3;

/// Where `writeProject` puts the million demo, project-relative.
pub const million_path = "scenes/crowd_million.json";

/// Where `writeProject` puts the million's creature and its mid level (the
/// files Swarmfall ships), project-relative.
pub const model_path = "assets/creatures/swarmling.glb";
pub const lod_model_path = "assets/creatures/swarmling_lod.glb";

/// **The million** (Phase 25 part 2): the same valley, a quarter of a million
/// simulated units with three visual-only followers each — 1,000,000 drawn,
/// GPU-driven — every one Swarmfall's swarmling in its own look (walking,
/// idling, scrambling up the pile; its attack named for a base with health),
/// its mid level past 24 m, cards past 120 m, and a sun whose two cascades
/// reach 350 m, under a camera over the middle of the road that takes in the
/// spawn disc, the gap and the base at once (the live drive's first camera
/// lost the swarm when it reached the base).
pub const million_json = std.fmt.comptimePrint(
    \\{{"zigame_scene":1,"entities":[
    \\{{"id":0,"name":"Camera","parent":null,"components":{{"Transform":{{"position":[80,230,300],"rotation":[-0.3173,0,0,0.9483],"scale":[1,1,1]}},"Camera":{{"mode":"perspective","fov":55,"near":0.1,"far":3000,"active":true}}}}}},
    \\{{"id":1,"name":"Sun","parent":null,"components":{{"Transform":{{"position":[0,50,0],"rotation":[-0.5,0.2,0.1,0.84],"scale":[1,1,1]}},"Light":{{"kind":"directional","color":[1,0.96,0.9,1],"intensity":1.5,"cast_shadows":true,"shadow_cascades":2,"shadow_distance":350}}}}}},
    \\{{"id":2,"name":"Valley","parent":null,"components":{{"Transform":{{"position":[-40,0,0],"scale":[56,1,56]}},"MeshRenderer":{{"mesh":"plane","material":"ground"}}}}}},
    \\{{"id":3,"name":"Base","parent":null,"components":{{"Transform":{{"position":[200,0,0],"scale":[8,6,8]}},"MeshRenderer":{{"mesh":"cylinder","material":"yellow"}},"Tag":{{"value":"base"}}}}}},
    \\{{"id":4,"name":"North Wall","parent":null,"components":{{"Transform":{{"position":[80,1.5,-70],"scale":[3,3,100]}},"MeshRenderer":{{"mesh":"cube","material":"metal"}},"RigidBody":{{"motion":"static"}},"Collider":{{"shape":"box","size":[1.5,1.5,50]}}}}}},
    \\{{"id":5,"name":"South Wall","parent":null,"components":{{"Transform":{{"position":[80,1.5,70],"scale":[3,3,100]}},"MeshRenderer":{{"mesh":"cube","material":"metal"}},"RigidBody":{{"motion":"static"}},"Collider":{{"shape":"box","size":[1.5,1.5,50]}}}}}},
    \\{{"id":6,"name":"Tower","parent":null,"components":{{"Transform":{{"position":[140,2,10],"scale":[12,4,12]}},"MeshRenderer":{{"mesh":"cylinder","material":"red"}},"RigidBody":{{"motion":"static"}},"Collider":{{"shape":"box","size":[6,2,6]}}}}}},
    \\{{"id":7,"name":"Swarm","parent":null,"components":{{"Transform":{{"position":[-40,0,0]}},"Crowd":{{"capacity":{d},"spawn_at_start":{d},"spawn_radius":110,"region_size":512,"cell_size":2,"tick_rate":30,"speed":3,"radius":0.35,"separation":1,"climb_density":6,"climb_height":3,"target_tag":"base","material":"#e0300a","unit_height":0.7,"followers":{d},"impostor_distance":120,"model":"{s}","walk_clip":"walk","idle_clip":"idle","look":"model","lod_model":"{s}","lod_distance":24,"attack_clip":"attack","climb_clip":"climb"}}}}}}
    \\]}}
, .{ million_units + 20_000, million_units, million_followers, model_path, lod_model_path });

/// Write the demos into the project at `root` as `scene_path` and
/// `million_path`, with the million's creature and its mid level at
/// `model_path` and `lod_model_path` (the folders made when missing).
/// Existing files of those names are replaced. Pick one as the start scene
/// with `zigame scenes <dir> start scenes/crowd.json` (or
/// `scenes/crowd_million.json`).
pub fn writeProject(io: std.Io, allocator: std.mem.Allocator, root: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const files = [_][2][]const u8{
        .{ scene_path, scene_json },
        .{ million_path, million_json },
        .{ model_path, @embedFile("../templates/swarmfall/assets/creatures/swarmling.glb") },
        .{ lod_model_path, @embedFile("../templates/swarmfall/assets/creatures/swarmling_lod.glb") },
    };
    for (files) |entry| {
        const absolute = try std.fs.path.join(allocator, &.{ root, entry[0] });
        defer allocator.free(absolute);
        if (std.fs.path.dirname(absolute)) |dir| try cwd.createDirPath(io, dir);
        try cwd.writeFile(io, .{ .sub_path = absolute, .data = entry[1] });
    }
}

test {
    _ = @import("demo_tests.zig");
}
