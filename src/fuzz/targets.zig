//! **Every reader of a stranger's file, as a fuzz target** (docs/TESTING.md ->
//! "Fuzzing"). Each target (one file under `targets/`) parses its input the
//! way the engine reads that file, USES the result the way the engine would (a
//! model's indices are walked, a scene is saved again, a replay is written back
//! out), frees everything, and returns. Where the engine also WRITES the
//! format, the target checks the property that matters most to a person —
//! **what the engine wrote, it reads back, byte for byte** — and answers
//! `error.FuzzOracle` when it does not.
//!
//! The seed corpus for each is `tests/fuzz/<name>/` (listed in
//! `tests/fuzz/corpus.zig`). A new target is a file here, a line in `all`, a
//! corpus folder, and its two tests in `fuzz_tests.zig`.
const std = @import("std");
const fuzz = @import("fuzz.zig");

pub const png = @import("targets/png.zig");
pub const jpeg = @import("targets/jpeg.zig");
pub const hdr = @import("targets/hdr.zig");
pub const gltf = @import("targets/gltf.zig");
pub const scene = @import("targets/scene.zig");
pub const prefab = @import("targets/prefab.zig");
pub const places = @import("targets/places.zig");
pub const tilemap = @import("targets/tilemap.zig");
pub const update_manifest = @import("targets/update_manifest.zig");
pub const replay = @import("targets/replay.zig");
pub const project_json = @import("targets/project_json.zig");
pub const import_sidecar = @import("targets/import_sidecar.zig");
pub const material = @import("targets/material.zig");
pub const strings = @import("targets/strings.zig");
pub const loose_json = @import("targets/loose_json.zig");
pub const save = @import("targets/save.zig");
pub const tar = @import("targets/tar.zig");
pub const pe_header = @import("targets/pe_header.zig");
pub const net_packet = @import("targets/net_packet.zig");
pub const zip = @import("targets/zip.zig");
pub const packed_file = @import("targets/packed_file.zig");
pub const credits = @import("targets/credits.zig");
pub const moves = @import("targets/moves.zig");
pub const procgen_graph = @import("targets/procgen_graph.zig");
pub const wfc = @import("targets/wfc.zig");
pub const procgen_edits = @import("targets/procgen_edits.zig");
pub const sound_recipe = @import("targets/sound_recipe.zig");
pub const progress = @import("targets/progress.zig");
pub const player_settings = @import("targets/player_settings.zig");
pub const subtitles = @import("targets/subtitles.zig");
pub const cube_lut = @import("targets/cube_lut.zig");
pub const model_picture = @import("targets/model_picture.zig");
pub const compressed = @import("targets/compressed.zig");
pub const garment = @import("targets/garment.zig");
pub const engine_release = @import("targets/engine_release.zig");
pub const engine_list = @import("targets/engine_list.zig");
pub const height_map = @import("targets/height_map.zig");
pub const animation_states = @import("targets/animation_states.zig");
pub const effect_file = @import("targets/effect_file.zig");
pub const old_names = @import("targets/old_names.zig");
pub const old_script = @import("targets/old_script.zig");
pub const old_script_play = @import("targets/old_script_play.zig");
pub const old_calls = @import("targets/old_calls.zig");
pub const format_steps = @import("targets/format_steps.zig");
pub const json_rewrite = @import("targets/json_rewrite.zig");
pub const cue = @import("targets/cue.zig");
pub const script_words = @import("targets/script_words.zig");
pub const named_looks = @import("targets/named_looks.zig");
pub const shader = @import("targets/shader.zig");
pub const ui_data = @import("targets/ui_data.zig");
pub const ui_font = @import("targets/ui_font.zig");
pub const ui_screen = @import("targets/ui_screen.zig");
pub const ui_text = @import("targets/ui_text.zig");
pub const nav_level = @import("targets/nav_level.zig");
pub const story = @import("targets/story.zig");
pub const creature = @import("targets/creature.zig");
pub const skeleton_body = @import("targets/skeleton_body.zig");
pub const pose_file = @import("targets/pose_file.zig");
pub const clip_file = @import("targets/clip_file.zig");

/// Every target, in the order the tests run them.
pub const all = [_]*const fuzz.Target{
    &png.target,
    &jpeg.target,
    &hdr.target,
    &gltf.target,
    &scene.target,
    &prefab.scene_target,
    &prefab.file_target,
    &tilemap.target,
    &places.target,
    &update_manifest.target,
    &replay.target,
    &project_json.target,
    &import_sidecar.target,
    &material.target,
    &strings.target,
    &loose_json.target,
    &save.target,
    &tar.target,
    &pe_header.target,
    &net_packet.target,
    &zip.target,
    &packed_file.target,
    &credits.target,
    &moves.target,
    &procgen_graph.target,
    &wfc.target,
    &procgen_edits.target,
    &sound_recipe.target,
    &progress.target,
    &player_settings.target,
    &subtitles.target,
    &cube_lut.target,
    &model_picture.target,
    &compressed.draco,
    &compressed.meshopt,
    &compressed.ktx2,
    &compressed.webp,
    &compressed.packed_model,
    &garment.target,
    &@import("targets/crowd_state.zig").target,
    &@import("targets/saved_coat.zig").target,
    &engine_release.target,
    &engine_list.target,
    &height_map.target,
    &animation_states.target,
    &effect_file.target,
    &old_names.target,
    &old_script.target,
    &old_script_play.target,
    &old_calls.target,
    &format_steps.target,
    &json_rewrite.target,
    &cue.target,
    &script_words.target,
    &named_looks.target,
    &shader.target,
    &ui_data.target,
    &ui_font.target,
    &ui_screen.target,
    &ui_text.target,
    &nav_level.target,
    &story.timeline,
    &story.talk,
    &story.quest,
    &creature.target,
    &skeleton_body.target,
    &pose_file.target,
    &clip_file.target,
};

/// The target called `name`, or null.
pub fn byName(name: []const u8) ?*const fuzz.Target {
    for (all) |target| {
        if (std.mem.eql(u8, target.name, name)) return target;
    }
    return null;
}
