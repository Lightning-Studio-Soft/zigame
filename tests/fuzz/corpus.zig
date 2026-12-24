//! **The fuzz seed corpus** (docs/TESTING.md -> "Fuzzing"): one folder per
//! target in `src/fuzz/targets.zig`, every file in it a seed the harness runs
//! as it is and then mutates. A crash the fuzzer finds is checked in here as
//! `repro-<what>.<ext>` next to the fix, so the corpus replay fails without it.
//!
//! Embedded, not read from disk: the corpus is a compile input of the test
//! binary, so adding a file re-runs the tests. `src/fuzz/fuzz_tests.zig` walks
//! these folders and fails when a file is on disk but missing from this list.
const std = @import("std");

pub const Seed = struct {
    name: []const u8,
    bytes: []const u8,
};

/// One target's seeds.
pub const Folder = struct {
    target: []const u8,
    seeds: []const Seed,
};

fn seed(comptime folder: []const u8, comptime name: []const u8) Seed {
    return .{ .name = name, .bytes = @embedFile(folder ++ "/" ++ name) };
}

pub const folders = [_]Folder{
    .{ .target = "png", .seeds = &.{
        seed("png", "gray-3x3.png"),
        seed("png", "gray-alpha-2x2-split-idat.png"),
        seed("png", "repro-chunk-length-wraps-32-bit.png"),
        seed("png", "repro-ihdr-claims-34mb.png"),
        seed("png", "repro-ihdr-claims-74mb.png"),
        seed("png", "repro-two-headers.png"),
        seed("png", "rgb-2x2.png"),
        seed("png", "rgba-1x1.png"),
        seed("png", "rgba-5x3-average.png"),
        seed("png", "rgba-5x3-none.png"),
        seed("png", "rgba-5x3-paeth.png"),
        seed("png", "rgba-5x3-sub.png"),
        seed("png", "rgba-5x3-up.png"),
        seed("png", "sprite-sheet-16x16.png"),
    } },
    .{ .target = "jpeg", .seeds = &.{
        seed("jpeg", "411-35x27.jpg"),
        seed("jpeg", "420-35x27.jpg"),
        seed("jpeg", "422-35x27.jpg"),
        seed("jpeg", "440-35x27.jpg"),
        seed("jpeg", "444-35x27.jpg"),
        seed("jpeg", "gray-35x27.jpg"),
        seed("jpeg", "one-pixel.jpg"),
        seed("jpeg", "progressive-420-35x27.jpg"),
        seed("jpeg", "progressive-gray-35x27.jpg"),
        seed("jpeg", "progressive-restarts-35x27.jpg"),
        seed("jpeg", "restarts-420-35x27.jpg"),
        seed("jpeg", "rgb-35x27.jpg"),
        seed("jpeg", "separate-scans-35x27.jpg"),
    } },
    .{ .target = "hdr", .seeds = &.{
        seed("hdr", "flat-16x4.hdr"),
        seed("hdr", "old-runs-6x2-bottom-up.hdr"),
        seed("hdr", "rle-16x4.hdr"),
        seed("hdr", "sky-32x16.hdr"),
    } },
    .{ .target = "gltf", .seeds = &.{
        seed("gltf", "blender-sparse-shape-key.glb"),
        seed("gltf", "extensions.gltf"),
        seed("gltf", "external-in-subfolders.gltf"),
        seed("gltf", "external-resources.gltf"),
        seed("gltf", "quantized-rig.gltf"),
        seed("gltf", "repro-glb-chunk-length-wraps-32-bit.glb"),
        seed("gltf", "repro-joint-128-of-a-2-joint-skin.glb"),
        seed("gltf", "repro-one-buffer-named-400-times.gltf"),
        seed("gltf", "repro-one-texture-named-hundreds-of-times.gltf"),
        seed("gltf", "repro-uri-absolute.gltf"),
        seed("gltf", "repro-uri-backslash-parent.gltf"),
        seed("gltf", "repro-uri-climbs-out.gltf"),
        seed("gltf", "repro-uri-file-scheme.gltf"),
        seed("gltf", "repro-uri-nul.gltf"),
        seed("gltf", "repro-uri-percent-encoded-parent.gltf"),
        seed("gltf", "repro-uri-windows-drive.gltf"),
        seed("gltf", "skinned-animated.glb"),
        seed("gltf", "skinned-animated.gltf"),
        seed("gltf", "sparse-over-base-and-zeros.gltf"),
        seed("gltf", "surface-layers.gltf"),
        seed("gltf", "textured-cube.glb"),
        seed("gltf", "triangle.gltf"),
        seed("gltf", "two-nodes.gltf"),
        seed("gltf", "variants.gltf"),
    } },
    .{ .target = "scene", .seeds = &.{
        seed("scene", "empty-main.json"),
        seed("scene", "every-component.json"),
        seed("scene", "hierarchy-order.json"),
        seed("scene", "repro-camera-priority-1e19.json"),
        seed("scene", "repro-color-lane-1e308.json"),
        seed("scene", "repro-entity-id-2147483648.json"),
        seed("scene", "repro-negative-zero.json"),
        seed("scene", "sandbox3d-main.json"),
        seed("scene", "screen-hud.json"),
        seed("scene", "screen-title.json"),
        seed("scene", "top-down-win.json"),
    } },
    .{ .target = "prefab_scene", .seeds = &.{
        seed("prefab_scene", "instances.json"),
        seed("prefab_scene", "refused-cycle-and-missing.json"),
        seed("prefab_scene", "repro-entity-id-4294967294.json"),
        seed("prefab_scene", "repro-instance-id-429494.json"),
        seed("prefab_scene", "repro-instance-id-524298.json"),
        seed("prefab_scene", "repro-position-1e308.json"),
    } },
    .{ .target = "prefab_file", .seeds = &.{
        seed("prefab_file", "nests-another.json"),
        seed("prefab_file", "player.json"),
        seed("prefab_file", "repro-entity-id-2147483647.json"),
    } },
    .{ .target = "tilemap", .seeds = &.{
        seed("tilemap", "crlf-blank-lines.txt"),
        seed("tilemap", "edges.txt"),
        seed("tilemap", "walls.txt"),
    } },
    .{ .target = "update_manifest", .seeds = &.{
        seed("update_manifest", "signed.json"),
        seed("update_manifest", "unsigned.json"),
    } },
    .{ .target = "replay", .seeds = &.{
        seed("replay", "ci-platformer.replay"),
        seed("replay", "every-kind.replay"),
        seed("replay", "repro-frames-1e300.replay"),
        seed("replay", "repro-nested-settings.replay"),
        seed("replay", "repro-step-9223372036854775807.replay"),
        seed("replay", "two-players-settings.replay"),
    } },
    .{ .target = "project_json", .seeds = &.{
        seed("project_json", "empty.json"),
        seed("project_json", "controllers.json"),
        seed("project_json", "every-section.json"),
        seed("project_json", "old-keys.json"),
        seed("project_json", "repro-a-key-twice-beside-old-keys.json"),
        seed("project_json", "repro-engine-that-is-no-version.json"),
        seed("project_json", "sandbox3d.json"),
        seed("project_json", "two-old-keys.json"),
    } },
    .{ .target = "import_sidecar", .seeds = &.{
        seed("import_sidecar", "model.json"),
        seed("import_sidecar", "repro-scale-9223372036854775807.json"),
        seed("import_sidecar", "sound.json"),
        seed("import_sidecar", "texture-sheet.json"),
    } },
    .{ .target = "material", .seeds = &.{
        seed("material", "emissive.json"),
        seed("material", "glass.json"),
        seed("material", "metal.json"),
        seed("material", "plastic.json"),
        seed("material", "wood.json"),
    } },
    .{ .target = "strings", .seeds = &.{
        seed("strings", "empty.json"),
        seed("strings", "table.json"),
    } },
    .{ .target = "loose_json", .seeds = &.{
        seed("loose_json", "a-key-twice-in-other-letters.json"),
        seed("loose_json", "broken-letters-and-text-behind.json"),
        seed("loose_json", "comments-and-a-comma-too-many.json"),
        seed("loose_json", "one-key.json"),
    } },
    .{ .target = "subtitles", .seeds = &.{
        seed("subtitles", "empty.json"),
        seed("subtitles", "two-names.json"),
        seed("subtitles", "voices.json"),
        seed("subtitles", "what-is-wrong.json"),
    } },
    .{ .target = "save", .seeds = &.{
        seed("save", "repro-entity-id-16777217.json"),
        seed("save", "repro-far-entity-id.json"),
        seed("save", "repro-number-9223372036854775807.json"),
        seed("save", "repro-row-key-not-its-persist-key.json"),
        seed("save", "repro-unkeyed-row-on-a-destroyed-keyed-id.json"),
        seed("save", "repro-version-5000000000.json"),
        seed("save", "slot.json"),
        seed("save", "the-scenes-own-under-another-key.json"),
        seed("save", "with-extras.json"),
    } },
    .{ .target = "tar", .seeds = &.{
        seed("tar", "bundle.tar"),
    } },
    .{ .target = "pe_header", .seeds = &.{
        seed("pe_header", "console-pe32.bin"),
        seed("pe_header", "console-pe32plus.bin"),
        seed("pe_header", "gui-pe32plus.bin"),
        seed("pe_header", "refused-cut-before-subsystem.bin"),
        seed("pe_header", "refused-efi-application.bin"),
        seed("pe_header", "refused-stand-in.bin"),
        seed("pe_header", "zigame-exe-headers.bin"),
    } },
    .{ .target = "net_packet", .seeds = &.{
        seed("net_packet", "ack-only.bin"),
        seed("net_packet", "actions.bin"),
        seed("net_packet", "cue-names.bin"),
        seed("net_packet", "cues.bin"),
        seed("net_packet", "hello.bin"),
        seed("net_packet", "inputs-and-digest.bin"),
        seed("net_packet", "lockstep-input.bin"),
        seed("net_packet", "refused-cut-inside-a-message.bin"),
        seed("net_packet", "refused-hello-another-version.bin"),
        seed("net_packet", "repro-an-address-for-a-version.bin"),
        seed("net_packet", "rollback-input.bin"),
        seed("net_packet", "roster.bin"),
    } },
    .{ .target = "zip", .seeds = &.{
        seed("zip", "kit-deflated.zip"),
        seed("zip", "kit-stored.zip"),
        seed("zip", "refused-absolute.zip"),
        seed("zip", "refused-climbs-out.zip"),
        seed("zip", "refused-not-a-zip.bin"),
    } },
    .{ .target = "credits", .seeds = &.{
        seed("credits", "empty.json"),
        seed("credits", "kit-and-fox.json"),
        seed("credits", "refused-path-climbs-out.json"),
        seed("credits", "refused-unknown-key.json"),
    } },
    .{ .target = "moves", .seeds = &.{
        seed("moves", "basic.moves.json"),
        seed("moves", "refused-bad-command.moves.json"),
    } },
    .{ .target = "procgen_graph", .seeds = &.{
        seed("procgen_graph", "default.gen.json"),
        seed("procgen_graph", "erosion-and-scatter.gen.json"),
        seed("procgen_graph", "refused-cycle.gen.json"),
    } },
    .{ .target = "wfc", .seeds = &.{
        seed("wfc", "corridor.wfc.json"),
        seed("wfc", "refused-unknown-border.wfc.json"),
    } },
    .{ .target = "procgen_edits", .seeds = &.{
        seed("procgen_edits", "empty.edits.json"),
        seed("procgen_edits", "refused-bad-op.edits.json"),
        seed("procgen_edits", "sphere-and-box.edits.json"),
    } },
    .{ .target = "sound_recipe", .seeds = &.{
        seed("sound_recipe", "music.recipe.json"),
        seed("sound_recipe", "refused-unknown-key.recipe.json"),
        seed("sound_recipe", "repro-loop-start-1e309.recipe.json"),
        seed("sound_recipe", "sound.recipe.json"),
    } },
    .{ .target = "progress", .seeds = &.{
        seed("progress", "empty.json"),
        seed("progress", "levels-and-settings.json"),
        seed("progress", "refused-future-version.json"),
        seed("progress", "repro-score-1e308.json"),
    } },
    .{ .target = "player_settings", .seeds = &.{
        seed("player_settings", "a-later-version.json"),
        seed("player_settings", "empty.json"),
        seed("player_settings", "two-players.json"),
        seed("player_settings", "what-is-no-setting.json"),
    } },
    .{ .target = "draco", .seeds = &.{
        seed("draco", "breaker-creases-normals.drc"),
        seed("draco", "breaker-i16.drc"),
        seed("draco", "breaker-i8-metadata.drc"),
        seed("draco", "breaker-uv-unfolded.drc"),
        seed("draco", "listed-i16.drc"),
        seed("draco", "listed-packed-indices.drc"),
    } },
    .{ .target = "meshopt", .seeds = &.{
        seed("meshopt", "color-8bit.bin"),
        seed("meshopt", "exponential.bin"),
        seed("meshopt", "octahedral-8bit.bin"),
        seed("meshopt", "sequence-later.bin"),
        seed("meshopt", "triangles-later.bin"),
        seed("meshopt", "vertices-earlier.bin"),
        seed("meshopt", "vertices-later.bin"),
    } },
    .{ .target = "ktx2", .seeds = &.{
        seed("ktx2", "etc1s-data.ktx2"),
        seed("ktx2", "etc1s-gray.ktx2"),
        seed("ktx2", "uastc-plain.ktx2"),
        seed("ktx2", "uastc-zstd.ktx2"),
    } },
    .{ .target = "webp", .seeds = &.{
        seed("webp", "lossless-colours.webp"),
        seed("webp", "lossless-palette-two-codes.webp"),
        seed("webp", "lossy-alpha-gradient.webp"),
        seed("webp", "lossy-alpha-plain.webp"),
        seed("webp", "lossy-eight-parts.webp"),
        seed("webp", "lossy-strong-edges.webp"),
        seed("webp", "repro-canvas-of-another-size.webp"),
        seed("webp", "repro-two-canvases.webp"),
    } },
    .{ .target = "packed_model", .seeds = &.{
        seed("packed_model", "draco_webp_bones.glb"),
        seed("packed_model", "meshopt_copies.glb"),
        seed("packed_model", "strip-copies.gltf"),
    } },
    .{ .target = "model_picture", .seeds = &.{
        seed("model_picture", "alpha-2x1.tga"),
        seed("model_picture", "mapped-2x2.tga"),
        seed("model_picture", "plain-2x2.bmp"),
        seed("model_picture", "refused-huge.tga"),
        seed("model_picture", "runs-4x2.tga"),
    } },
    .{ .target = "cube_lut", .seeds = &.{
        seed("cube_lut", "domain-2.cube"),
        seed("cube_lut", "identity-2.cube"),
        seed("cube_lut", "refused-1d.cube"),
    } },
    .{ .target = "garment", .seeds = &.{
        seed("garment", "pinned-sheet.gltf"),
        seed("garment", "refused-nan-position.gltf"),
        seed("garment", "skinned-animated.gltf"),
        seed("garment", "textured-cube.glb"),
        seed("garment", "triangle.gltf"),
        seed("garment", "two-nodes.gltf"),
    } },
    .{ .target = "crowd_state", .seeds = &.{
        seed("crowd_state", "refused-slot-past-capacity.bin"),
        seed("crowd_state", "repro-counters-at-max.bin"),
        seed("crowd_state", "repro-unit-3e38-metres-out.bin"),
        seed("crowd_state", "two-crowds.bin"),
    } },
    .{ .target = "engine_release", .seeds = &.{
        seed("engine_release", "kept-state.json"),
        seed("engine_release", "foreign-page.json"),
        seed("engine_release", "runtimes-1.0.0.json"),
    } },
    .{ .target = "engine_list", .seeds = &.{
        seed("engine_list", "two-releases.json"),
        seed("engine_list", "wrong-entries.json"),
    } },
    .{ .target = "height_map", .seeds = &.{
        seed("height_map", "gray16-3x3.png"),
        seed("height_map", "gray16-70x70-split-idat.png"),
        seed("height_map", "gray16-alpha-2x2.png"),
        seed("height_map", "gray8-2x2.png"),
        seed("height_map", "raw-3x3.r16"),
        seed("height_map", "refused-colour-1x1.png"),
    } },
    .{ .target = "animation_states", .seeds = &.{
        seed("animation_states", "hero.states.json"),
        seed("animation_states", "refused-state-for-states.states.json"),
        seed("animation_states", "wrong-names.states.json"),
    } },
    .{ .target = "old_names", .seeds = &.{
        seed("old_names", "both-names.json"),
        seed("old_names", "laid-out-by-hand.json"),
        seed("old_names", "outgrown.json"),
        seed("old_names", "reactions.json"),
        seed("old_names", "refused-cut-off.json"),
        seed("old_names", "repro-text-past-its-field.json"),
    } },
    .{ .target = "old_script", .seeds = &.{
        seed("old_script", "both-names.lua"),
        seed("old_script", "door.lua"),
        seed("old_script", "own-names.lua"),
        seed("old_script", "refused-not-lua.lua"),
    } },
    .{ .target = "old_script_play", .seeds = &.{
        seed("old_script_play", "bare.txt"),
        seed("old_script_play", "claw.txt"),
        seed("old_script_play", "compared.txt"),
        seed("old_script_play", "fallback.txt"),
        seed("old_script_play", "hand.txt"),
        seed("old_script_play", "nested.txt"),
        seed("old_script_play", "read-too.txt"),
    } },
    .{ .target = "old_calls", .seeds = &.{
        seed("old_calls", "check.yml"),
        seed("old_calls", "play.sh"),
        seed("old_calls", "settings.json"),
    } },
    .{ .target = "format_steps", .seeds = &.{
        seed("format_steps", "credits.json"),
        seed("format_steps", "credits-of-the-version-between.json"),
        seed("format_steps", "newer-world-in-a-snapshot-with-sorted-keys.json"),
        seed("format_steps", "refused-a-newer-zigame.json"),
        seed("format_steps", "scene.json"),
        seed("format_steps", "snapshot.json"),
    } },
    .{ .target = "json_rewrite", .seeds = &.{
        seed("json_rewrite", "laid-out-by-hand.json"),
        seed("json_rewrite", "one-line.json"),
        seed("json_rewrite", "refused-a-key-twice.json"),
        seed("json_rewrite", "tabs.json"),
    } },
    .{ .target = "cue", .seeds = &.{
        seed("cue", "flinch.cue.json"),
        seed("cue", "hit.cue.json"),
        seed("cue", "refused-no-such-field.cue.json"),
    } },
    .{ .target = "script_words", .seeds = &.{
        seed("script_words", "not-lua.lua"),
        seed("script_words", "player.lua"),
    } },
    .{ .target = "shader", .seeds = &.{
        seed("shader", "names-of-its-own.wgsl"),
        seed("shader", "names-the-engine-has-too.wgsl"),
        seed("shader", "refused-a-name-1.0.0-had.wgsl"),
        seed("shader", "refused-cut-off.wgsl"),
    } },
};

/// The seeds of `target`, or an empty list.
pub fn seedsOf(target: []const u8) []const Seed {
    for (folders) |folder| {
        if (std.mem.eql(u8, folder.target, target)) return folder.seeds;
    }
    return &.{};
}
