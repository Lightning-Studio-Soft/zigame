# Compressed models: what was ported, and from where

Nothing here links C or C++. Each decoder is a Zig port of the format's reference decoder, read at
the pinned release below and compared with it. Why a port and not the library: a C++ `abort` or
exception would take the editor down, a Zig error does not, and the core tier stays free of C.

| Format | Reference | Release | Licence | Files |
| --- | --- | --- | --- | --- |
| Draco (`KHR_draco_mesh_compression`) | <https://github.com/google/draco> | 1.5.7 | Apache-2.0 | `draco*.zig` |
| meshopt (`EXT_meshopt_compression`, `KHR_meshopt_compression`) | <https://github.com/zeux/meshoptimizer> | 1.2 | MIT | `meshopt.zig` |
| KTX2 (`KHR_texture_basisu`) | <https://github.com/BinomialLLC/basis_universal> | 1.16.4 | Apache-2.0 | `ktx2.zig`, `basis_*.zig`, `bits.zig` |
| WebP (`EXT_texture_webp`) | <https://chromium.googlesource.com/webm/libwebp> | 1.6.0 | BSD-3-Clause | `webp*.zig`, `bits.zig` |

The licences and copyright lines ship in `THIRD_PARTY_NOTICES.md`.

## Draco

Read: bitstream 2.2 (the one the glTF extension names), triangle
meshes, sequential and edge-breaker connectivity, the plain and the valence traversal, all eleven
number types, and the guesses an encoder of that bitstream can write: difference, parallelogram,
constrained multi-parallelogram, texture coordinates (portable), geometric normal, over the wrap
and both octahedron transforms.

Left out: bitstreams before 2.2, point clouds, and the predictions only those bitstreams used
(multi-parallelogram, the old texture-coordinate scheme, the predictive traversal).

Different from the reference on purpose:

- **An edge is joined once.** The corner table refuses to overwrite an opposite corner, so every
  walk around a vertex ends. The reference checks this in some places and trusts the file in others.
- **Packed indices may be smaller than a byte a corner.** The reference refuses such a file, and
  its own encoder writes them for a regular grid.
- Memory and steps come out of a `Budget`, not the counts in the file.

Proof: 3,000 made-up meshes (grids, rings and spheres with holes, seams, hard edges, several parts;
every speed, method, prediction and number type; 1.4 million triangles) encoded by the reference,
decoded by both, compared index by index and byte by byte. For this the reference's
check on packed indices (the second difference above) was switched off in the scratch copy; with it,
the reference refuses some of them. 2,970 come out the same. The other 30 the reference refuses
("Failed to decode point attributes") although its own encoder wrote them, and they are refused here
too; why they fail was not looked into. `fixtures/draco/` keeps 17 of them, which between them hold every method, coding and number
type, with the SHA-256 of the reference's answer.

The answer's layout, for making more: little-endian `u32` point count, triangle count and attribute
count, three `u32` a triangle, then for each attribute five `u32` (type, data type, components,
normalized, unique id) and the value of every point in order.

Not proved against files: the plain octahedron transform (an older encoder's), which the 1.5.7
encoder cannot write. It is the canonicalized one, which is proved, without its turn.

## meshopt

Read: vertex codec versions 0 and 1, triangle and sequence codecs versions 0 and 1, and the
octahedral, quaternion, exponential and colour filters. Ported from the portable path (not the SIMD
one), with every read checked instead of the reference's "at most sixteen bytes from here".

Proof: 3,991 made-up buffers (every codec version, filter and encoder level; floats, 16-bit and 8-bit
numbers, constants and noise, 4 to 256 bytes a vertex) packed by the reference built with
`MESHOPTIMIZER_NO_SIMD`, unpacked by both: the same bytes in all of them. `fixtures/meshopt/` keeps
one of each codec version and filter with the reference's answer beside it.

## KTX2 and Basis Universal

Read: the largest picture of a two-dimensional texture, ETC1S ("BasisLZ") and UASTC, the latter plain
or in Zstandard (the standard library's decoder), to eight-bit red, green, blue and alpha. Colours
inside a UASTC block are mixed as the reference mixes them for plain pixels, whatever colour space
the file names. A red and green texture comes out as red and green, where the reference leaves green
in alpha.

Left out: `.basis` files, the ETC1S video form, the other graphics-card formats KTX2 can hold, and
UASTC HDR.

Proof: 840 made-up pictures (gradients, noise, flat colours, palettes, hard edges, four kinds of
alpha, 1 to 320 pixels a side) encoded by `basisu` in seven ways (both codecs, with and without
Zstandard, packed harder, all sizes, four qualities), and 400,000 blocks of random bytes through
both UASTC decoders: every pixel the same, and the same 14,811 blocks refused. 105,000 changed copies
of 70 of the files ended in pixels or an error in a build that stops on any overflow or bad index.

## WebP

Read: a still picture, lossy (VP8 key frame, with its alpha plain or compressed, in each of the four
orders) and lossless (VP8L, every transform). Colour at half size is filled in and turned to red,
green and blue as libwebp does by default.

Left out: moving pictures (named as such), colour profiles, and dithering, which libwebp's own
decoder call leaves off too.

Proof: 2,420 made-up pictures (the same kinds as above, 1 to 1,500 pixels a side) through libwebp's
encoder with its settings drawn at random (lossy and lossless, every level, both edge filters, one to
eight parts, one to four segments, alpha three ways), decoded by `WebPDecodeRGBA` and by this: all
67,509,233 pixels the same. 390,000 changed copies ended in pixels or an error in a build that stops
on any overflow or bad index. None of those files had plain alpha in an order of its own, so those
three orders were checked on one file changed by hand and read by both.

## Whole models

`fixtures/models/` is one scene made for these tests in Blender 5.2.2 (a tube on six bones with a
shape key and a clip, a card with a see-through picture, a pebble placed three times), saved four
ways: `plain.glb` with nothing packed, `draco_webp_bones.glb` with Blender's Draco, WebP and "all bone
influences" options, and through gltfpack 1.2 as `quantized.glb` (`-km -ke`) and `meshopt_copies.glb`
(`-km -ke -mi -cc`). `convert_tests.zig` matches each converted model to its plain one, triangle by
triangle.

## Changed copies, kept running

`zig build fuzz` has a target for each decoder and one for the whole rewrite
(`src/fuzz/targets/compressed.zig`, docs/TESTING.md → "Fuzzing"), each on a small allowance of
memory and steps. Its seeds are copies of the fixtures here.
