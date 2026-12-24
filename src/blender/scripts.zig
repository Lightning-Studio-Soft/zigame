//! **The Python zigame ships for Blender**, embedded (docs/ASSETS.md → "The
//! art pipeline"). One table, so the add-on the setup writes, the runner the
//! headless jobs use, the stage checks and the pipeline stages are the same
//! bytes everywhere and a test can hold each to being Python at all.
//!
//! - `lib` — the shared library (`scripts/lib.py`): the job runner, rendering,
//!   export, the scene report. Copied into every job folder and into the add-on.
//! - `bootstrap` — the headless runner (`--python <job>/bootstrap.py`).
//! - `addon_init`, `startup` — the add-on (`addons/zigame/__init__.py`) and
//!   the startup script that enables it (`addon.zig`).
//! - `jobs` — what `blender_render`, `blender_export` and the `report` stage run.
//! - `checks` — `art_check_mesh` / `_rig` / `_animation`.
//! - `stages` — the character workflow, one script per stage, each callable as
//!   `blender_run`'s `stage`; `character` runs them all.
const std = @import("std");
/// A browser game writes no project files, so none of these are in its download.
const web = @import("builtin").cpu.arch.isWasm();

pub const lib = if (web) "" else @embedFile("scripts/lib.py");
pub const bootstrap = if (web) "" else @embedFile("scripts/bootstrap.py");
pub const addon_init = if (web) "" else @embedFile("scripts/addon_init.py");
pub const startup = if (web) "" else @embedFile("scripts/startup.py");

/// A script a job runs, by name.
pub const Named = struct {
    name: []const u8,
    source: []const u8,
    /// One line for the tool description and the guide.
    summary: []const u8,
    /// Its answer is what it is run for (`report`, `lods`), so `blender_stage`
    /// waits for it unless it is told not to.
    answers: bool = false,
    /// The `.glb` it writes itself when it is given no `to`:
    /// `assets/models/<the .blend's name>` and this. "" for a stage that only
    /// saves its file.
    writes: []const u8 = "",
};

/// What the render, export and report jobs run.
pub const jobs = if (web) [_]Named{} else [_]Named{
    .{ .name = "render", .source = @embedFile("scripts/jobs/render.py"), .summary = "named views or a turntable to PNGs" },
    .{ .name = "export", .source = @embedFile("scripts/jobs/export.py"), .summary = "the file to a binary glTF" },
    .{ .name = "report", .source = @embedFile("scripts/jobs/report.py"), .summary = "every object and action in the file" },
};

/// The three stage checks.
pub const checks = if (web) [_]Named{} else [_]Named{
    .{ .name = "mesh", .source = @embedFile("scripts/checks/mesh.py"), .summary = "triangles, manifold, facing flips, loose parts and scraps, symmetry, topology (GLB fans read back), UVs" },
    .{ .name = "rig", .source = @embedFile("scripts/checks/rig.py"), .summary = "bones, influences, weights, every deforming bone bent and measured, worst poses rendered" },
    .{ .name = "animation", .source = @embedFile("scripts/checks/animation.py"), .summary = "clip lengths, loop seams, foot sliding" },
};

/// The pipeline stages, in the order the character workflow runs them; every
/// one is a `blender_run` stage, and `character` runs the first six.
pub const stages = if (web) [_]Named{} else [_]Named{
    .{ .name = "base_mesh", .source = @embedFile("scripts/pipeline/base_mesh.py"), .summary = "a stylized humanoid from a parameter set (skin modifier, subdivided)" },
    .{ .name = "retopo", .source = @embedFile("scripts/pipeline/retopo.py"), .summary = "under a triangle budget, cleaned, smooth" },
    .{ .name = "uvs", .source = @embedFile("scripts/pipeline/uvs.py"), .summary = "smart UV project" },
    .{ .name = "materials", .source = @embedFile("scripts/pipeline/materials.py"), .summary = "flat colour-ID materials and COLOR_0 masks for toon" },
    .{ .name = "rig", .source = @embedFile("scripts/pipeline/rig.py"), .summary = "a 17-bone game armature fitted to the landmarks, automatic weights, 4 influences" },
    .{ .name = "poses", .source = @embedFile("scripts/pipeline/poses.py"), .summary = "an idle and a walk keyed as looping actions" },
    .{ .name = "export", .source = @embedFile("scripts/pipeline/export.py"), .summary = "glTF into assets/", .writes = ".glb" },
    .{ .name = "character", .source = @embedFile("scripts/pipeline/character.py"), .summary = "every stage above but export, in order" },
    .{ .name = "report", .source = @embedFile("scripts/jobs/report.py"), .summary = "what the file holds", .answers = true },
    // Levels of detail (docs/ASSETS.md -> "Levels of detail"): sized by what
    // a player could see, never by a triangle count.
    .{ .name = "lods", .source = @embedFile("scripts/pipeline/lods.py"), .summary = "levels of detail sized by on-screen error: each mesh reduced as far as it stays within `levels` pixels at the closest `view`, borders kept, into one glb with nodes LOD0, LOD1, LOD2, and the Lod distances and fields to apply", .answers = true, .writes = "_lods.glb" },
    // Made to a bar (docs/ASSETS.md -> "Made to a bar"): one smooth sculpted
    // piece from signed distances, painted in cel-friendly colour regions,
    // mapped; each answers its triangles, smoothness and silhouette.
    .{ .name = "creature", .source = @embedFile("scripts/pipeline/creature.py"), .summary = "a stylised creature or character from a JSON description (preset fox, cat or kit; quadruped or biped): one smooth sculpted body with a face, ears and a tail, rigged, idle/run/jump" },
    .{ .name = "rock", .source = @embedFile("scripts/pipeline/rock.py"), .summary = "a chunky faceted stylised rock, lighter on top, optional moss" },
    .{ .name = "island", .source = @embedFile("scripts/pipeline/island.py"), .summary = "a floating island chunk: a grass top with a soft lip, dirt, then an inverted mountain of faceted rock with hanging spikes" },
    .{ .name = "tree", .source = @embedFile("scripts/pipeline/tree.py"), .summary = "a stylised tree (round canopy of puffs, or a pine's scalloped tiers) on a flared trunk, rigged with a looping sway" },
    .{ .name = "bush", .source = @embedFile("scripts/pipeline/bush.py"), .summary = "a cushion of leaf puffs, lit on the crowns, with berries" },
    .{ .name = "crystal", .source = @embedFile("scripts/pipeline/crystal.py"), .summary = "a cluster of glowing faceted gems out of a small rock" },
    .{ .name = "lantern", .source = @embedFile("scripts/pipeline/lantern.py"), .summary = "a ribbed glowing paper lantern, hanging or standing" },
};

/// The stage named `name`, or null.
pub fn stage(name: []const u8) ?*const Named {
    for (&stages) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

/// The check script for a kind.
pub fn check(name: []const u8) ?*const Named {
    for (&checks) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

/// The job script named `name`.
pub fn job(name: []const u8) ?*const Named {
    for (&jobs) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

/// The stage names, comma-separated, for a refusal that lists them.
pub fn stageNames(buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    for (&stages, 0..) |entry, index| {
        if (index > 0) writer.writeAll(", ") catch break;
        writer.writeAll(entry.name) catch break;
    }
    return writer.buffered();
}

/// The longest of the files `addon.zig` writes (its compare buffer).
pub const largest_script: usize = blk: {
    var largest: usize = 0;
    for ([_][]const u8{ lib, bootstrap, addon_init, startup }) |source| {
        if (source.len > largest) largest = source.len;
    }
    break :blk largest;
};

test {
    _ = @import("scripts_tests.zig");
    _ = @import("made_art_tests.zig");
    _ = @import("art_checks_tests.zig");
    _ = @import("stage_params.zig");
}
