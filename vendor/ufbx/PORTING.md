# ufbx: vendored

Upstream: [ufbx/ufbx](https://github.com/ufbx/ufbx) at the release **v0.24.0**
(commit `11d3539f95bd65216549f2a961fb3f087c6df800`, 2026-12-06). **MIT** or public domain
(Unlicense); zigame takes it under MIT. `LICENSE` is kept as shipped, and
`THIRD_PARTY_NOTICES.md` carries it.

It reads `.fbx` and `.obj` (with `.mtl`) for the import doors only: `src/assets/fbx.zig` turns
what it reads into a `.glb` (docs/ASSETS.md, "FBX and OBJ").

| File | sha256 |
| --- | --- |
| `ufbx.c` | `8f56802e4b7760cf86bd8674440dc89bef0d48f21dc1bfa29d9037bd84dd7b2c` |
| `ufbx.h` | `944ab643602fcc8aef6637b5e459831ddcb56fa102216e4c481d361793d8950e` |
| `LICENSE` | `0dd48ebadf52273c736256325c8f078c03c8bb4facee22a4122de0ad3f615391` |
| `ufbx_translate.c` | ours: the translate-c root, one `#include` |

They come from the tag's tarball (`codeload.github.com/ufbx/ufbx/tar.gz/refs/tags/v0.24.0`, sha256
`88905580adc06bac03540c5b9bb0320227983ae8314278578d27651cd83999f6`).

**No patches.** `.gitattributes` marks the upstream files `-text`, so a checkout keeps their bytes.
A bump is a re-import: replace the three files, refresh this table, then run
`tools/zig build test:all -Dtest-filter=fbx`.

## What is compiled in

`build.zig` (`ufbx_defines`) leaves out what the importer never calls, which is also code a hostile
file can't reach:

- `UFBX_NO_STDIO`: ufbx has no way to open a file. The bytes come from zigame, and an `.mtl` or a
  texture goes through a callback that stays in the model's own folder.
- `UFBX_NO_SUBDIVISION`, `UFBX_NO_TESSELLATION`, `UFBX_NO_GEOMETRY_CACHE`,
  `UFBX_NO_SCENE_EVALUATION`, `UFBX_NO_SKINNING_EVALUATION`.

## Where it is linked

Into the `zigame` executable and the full test binary. Never the core tier (`src/core.zig`), the
browser build, `zigame-server` or the engine library: they see only the hook in
`src/assets/model_convert.zig`, which `src/main.zig` fills.

## Calling it from Zig

Pass and return by value only whole matrices, integers and pointers. `ufbx_vec2`, `ufbx_vec3`,
`ufbx_vec4` and `ufbx_quat` are unions of `x, y, z` and `v[3]`: on arm64 C passes them in
floating-point registers and Zig 0.17.0-dev.1963 doesn't, so each side reads other numbers (measured
on an Apple M5, 2026-12-13: C given 1, 2, 3 saw 1, 0.5, 0.5; the same struct without the union was
right). `src/assets/fbx_vector.zig` has that maths in Zig, and `fbx_vector_tests.zig` lists every
ufbx function the importer calls and checks its types.
