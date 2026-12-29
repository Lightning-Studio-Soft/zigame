# Assets

Bring your own pictures, models, sounds, fonts and skies. A file that lives anywhere
becomes a file in the project and, when you ask, the thing that shows it — in
one call, through one op, behind three doors.

> The **engine** half is here, and the
> editor's — the drop target on the preview, the Import-settings card and the
> `/assets` sheet — is at the bottom, built on exactly these ops and holding no
> asset logic of its own.

## The doors

| Door | How |
| --- | --- |
| Click | drop a file on the preview, or `/assets` (editor; both call `import_asset`) |
| CLI | `zigame asset <dir> add <file> [--kind K] [--at x,y,z] [--onto <id>] [--fit-height M] [--license L --author A --source S] [--json]` |
| MCP | `import_asset { path, kind, at, onto, fit_height, license, author, source, title, attribution }` |

a whole kit — many files, a folder or a ZIP — in one call and one checkpoint
("Importing a kit" below):

| Door | How |
| --- | --- |
| Click | `/import_assets <file\|folder\|kit.zip> [more …] [--into F] [--kinds model,texture] [--within F] …` |
| CLI | `zigame asset <dir> add <file\|folder\|kit.zip>... [--into F] [--kinds K] [--within F] [--fit-height M] [--license L …] [--json]` |
| MCP | `import_assets { paths, into, kinds, within, fit_height, license, author, source, title, attribution }` |

a download, asked first ("Fetching from the web"), and where things came from
("Credits and licences"):

| Door | How |
| --- | --- |
| Click | `/fetch_asset <https-url> […]` (an approval card first) · `/credit_asset <path> [--license L …] [--remove]` |
| CLI | `zigame asset <dir> fetch <https-url> […]` · `zigame asset <dir> credit <path> [--license L --author A --source S --title T --attribution TEXT] \| --remove \| --refresh` |
| MCP | `fetch_asset { url, … }` (**asks the person**: `requires_user_interaction`) · `credit_asset { path, license, author, source, title, attribution, remove }` |

and, for looking and removing:

| Door | How |
| --- | --- |
| Click | the `/assets` sheet |
| CLI | `zigame asset <dir> ls [--json]` · `zigame asset <dir> rm <path> [--force]` |
| MCP | `list_assets` · `remove_file {path}`, which asks (docs/PROJECT_FORMAT.md → "Removing a file") |

Deleting a person's file is the person's decision, like `rollback` and `undo`
(docs/HISTORY.md's rule, same reason): the sheet and `rm --force` are theirs.
`list_assets` tells the agent which assets have no users, and its `remove_file`
asks for each one, never takes a used file, and never one Undo could not bring back.

## Check a creature

Check the exported skin before showing it. From the project folder run

```sh
zigame check-creature . assets/fox.glb --questions
zigame check-creature . --entity 7 --json
```

In the chat use `/check_creature assets/fox.glb`. An agent calls
`check_creature` with `{"entity":7,"detail":true}` or `{"model":"assets/fox.glb"}`.
The first reads the entity's **Fur**, including the maps, part and length.
The second reads the model and its optional declarations. Without a coat the
report says the fur tests were skipped. Mesh and weight tests still run.
A file check needs no running scene, Blender, GPU or Python.

Look at `.zigame/creature/marks.png` from the front, right, back and left.
Red marks are the places to look, including warnings. The sheet shows the
skin in its rest pose. For the actual coat, take a screenshot in game.
`report.json` beside the picture gives the amount, limit, suggested repair
and locations for each finding. `--out .zigame/wolf` keeps a separate pair.
A failure exits 1. A warning invites a look and leaves the exit code alone.
The short agent reply gives a sample. Ask for `detail` for the report or
`questions` for the reviewer's list.

### Declare a place on purpose

Put `fox.glb.creature.json` beside `fox.glb`. Even `{}` opts the file into
`zigame check`. A model without that file is left alone. The schema is
`.zigame/schema/creature.schema.json` or `get_schema` with
`{"component":"creature","full":true}`. This example names a pair of soles.

```json
{
  "part": "Body",
  "shape": "assets/coat/shape.png",
  "color": "assets/coat/dye.png",
  "long": 0.1,
  "bare": [
    {"name":"front soles","at":[0.07,0,0.12],"reach":[0.05,0.02,0.08]}
  ],
  "limits": {"hole_mm":12},
  "drawing": {"eye height / head width":0.15}
}
```

- Use a node name for `part`. Otherwise the largest skinned node by face
  count is the body, falling back to the largest mesh. A `#Node` selects
  the body too. Name different parts distinctly. Other nodes can fill
  openings such as eye sockets and get their own face and rim tests.
- The three coat fields are optional. `long` is the maximum length in
  metres. Omitted maps mean upright full-length hair and plain dye.
  With none of the three, project validation looks for active Fur on
  the model in scenes. Supply the fields to check a coat on disk instead.
  An explicit entity check always follows the selected entity.
- `at` and `reach` are the centre and three radii of an ellipsoid in model
  metres after import, before the entity transform. X runs across, Y up,
  Z forward. A positive X matches both sides unless `"both":false`.
  Only sharp valleys, bald spots and steep length changes can be excused.
  Each place gets a line in `excused`, even at zero. The first matching
  place gets the length in mm or area in cm2 before patch sizes are tested.
  Check these totals for a region that covers too much.
- `limits` changes individual defaults listed in the schema. The amount
  for valleys, bare spots, abrupt changes and partings is the total over
  patches that each passed the stated threshold. Each location gives
  the nearest skin vertex's strongest bone, coordinates and amount.
  Abrupt changes also give the peak mm change per mm of skin. Cuts use
  the 98th percentile and name the worst pair. Up to 256 places per
  finding are listed. All affected samples are marked.
- `drawing` compares ratios. Use two parts starting with `eye`, a
  `nose` part for nose width, and `head` and optionally `jaw` bones.
  Stand the feet at Y zero. The report gives the measured ratios and
  warns on a difference over 25 percent by default.

The tests weld positions to a millionth of a metre. An open rim over
12 mm counts unless the median distance to another part is at most 6 mm.
The layout and coat are sampled on a 512 by 512 grid in the first UV tile.
Small marks between samples can escape it. The distances suit a small animal.
A wide mirrored UV layout, deliberate folds and large props can raise
findings. Hair tips and round eyes are estimates, without wind or animation.

**Ask someone who has not seen the work.** Put the drawing beside all four
rendered views and a clip from the game. Have them answer the questions
before showing the findings. The numbers cannot judge charm, likeness or
motion. Watch the eyelids, mouth corners and ear roots through a whole move.

## What an import does

```
zigame asset ./mygame add ~/Downloads/crate.glb --at 2,0,-3
```

1. **Decides the kind.** From the extension (`--kind` overrides): `.png` `.jpg`
   `.jpeg` → texture, `.glb` `.gltf` → model, `.wav` `.ogg` → sound, `.ttf` `.ttc`
   `.otf` → font, `.hdr` → hdri. An extension the engine does not know is
   refused, not guessed. An `.fbx` or an `.obj` is a model too: it is turned
   into a `.glb` first ("FBX and OBJ", below), and so is a glTF whose data is
   compressed ("Compressed models").
2. **Reads the bytes and proves they are that kind** — the picture decodes, the
   glTF parses (with its own directory as the resolver, so a two-file `.gltf`
   validates the way it will load), the WAV has `RIFF`/`WAVE`, the OGG has
   `OggS`, the font has a TrueType or `OTTO` magic, the `.hdr` decodes to its
   last scanline (`image/hdr.zig`, bounded). A `.png` that is not a picture
   fails here instead of silently never appearing six frames later, and the
   refusal says what the file is (*a CMYK JPEG, made for print; save it as RGB*).
3. **Copies it to `assets/<kind>/<name>`**, deduplicated by content (below).
4. **Writes a sidecar** — only if the import decided something (below).
5. **Makes the entity**, if you gave it a position or a target (below).
6. **Commits one checkpoint**: `edit: Imported crate.glb as Crate`. Undo takes
   the whole thing back: the file, the entity and the scene edit.

### A file an import converts

Some files are turned into one the engine reads before they are kept. All of
them go through `converted_import.place` (`src/assets/converted_import.zig`),
whatever did the converting:

- The file takes its original's name with the new extension, in the folder of
  its kind. The original is not kept.
- Its sidecar says what it was made from: `source`, the original's file name,
  and `source_id`, a hash of its whole path. The path itself is never written: a
  project is shared, and a home folder is nobody else's business.
- **The same original imported again replaces the file, in place**, wherever in
  the project it has been moved to. The scenes that use it, its scale and its
  other import settings stay. If nothing changed, nothing is written.
- A file of the same name that came from somewhere else, or that you put there
  by hand, is never written over: the new one becomes `_2`.

The path is what tells two originals apart, so a teammate who imports the same
file from another folder gets a second copy unless its bytes are the same.

### Where files land

| Kind | Directory | Extensions |
| --- | --- | --- |
| texture | `assets/textures/` | `.png`, `.jpg`/`.jpeg` |
| model | `assets/models/` | `.glb`, `.gltf`; `.fbx` and `.obj` land as `.glb` |
| sound | `assets/sounds/` | `.wav`, `.ogg` |
| font | `assets/fonts/` | `.ttf`, `.ttc`, `.otf` |
| hdri | `assets/skies/` | `.hdr` (Radiance RGBE) |

**Why `hdri` is its own kind, not a texture.** A texture is something a surface
can wear, and the material pipeline reads PNG and JPEG: calling a `.hdr` a texture
would offer it in every `Material` slot and then draw nothing. What a panorama is
FOR is the scene's sky (`Environment.hdri`, docs/RENDERING.md → "Environment"),
so that is what its kind says, what its folder is called and what a drop does
with it.

`list_assets` reports two more kinds it never *imports*: `material` for an
`assets/materials/*.json` (authored, not imported) and `other` for anything the
engine has no reader for (a `.map` tilemap, a README, a `.blend` kept next to
the export).

A `.gltf` with external buffers or images brings them along: they are copied
next to the model under the same relative names the file itself uses, so the
references still resolve. They are **not** renamed or deduplicated — their paths
are written inside the model.

### External files: the model's own folder, and nothing else

A model is a stranger's file, and its buffer and image URIs are strings the
stranger wrote. **A glTF may name `data:` URIs and files inside its own folder
(or a folder under it) — nothing else.** Anything else is an error naming the
URI (`gltf.Error.RefusedUri`):

```
assets/models/crate.gltf: buffers[0]: uri "%2e%2e/%2e%2e/secret.bin" climbs out of the model's folder
```

The rule is `gltf.externalPath`, applied once, in the loader, to every
external URI **before any resolver is asked for it** — so the renderer's
cache, `zigame check`, the physics' mesh shapes, the importer and a parse from
memory (the fuzz harness, a browser) all read exactly the same files. In
order:

1. `%XX` escapes are decoded, **once**: `%2e%2e/` is `../`, and `%252e%252e/`
   is a folder literally named `%2e%2e` (a second decode — the importer used
   to do one — would make it `..`);
2. a control byte is refused (a NUL cuts a C path short);
3. a `:` is refused: a scheme (`file:`, `https:`), a drive (`C:\`, `C:x`), an
   NTFS stream;
4. a leading `/` or `\` is refused: an absolute path or a `\\server` share;
5. `\` becomes `/`, `.` segments go, and each `..` removes the segment before
   it — a `..` with nothing left to remove climbs out and is refused, so
   `textures/../wood.png` is fine and `textures/../../x` is not;
6. a segment ending in a dot or a space is refused (Windows drops them, so
   `.. ` and `...` reach the parent there), and a path left empty names no
   file.

What the loader records in `Model.dependencies`, and what a resolver is
handed, is the path that comes out: decoded, `/`-separated, inside the folder.
Nobody decodes it again. The importer copies exactly those paths next to the
model, so a model it accepted can only ever bring files from beside it; a
model it refuses copies nothing, not even itself (`asset add` fails with the
loader's sentence). A scene naming such a model is a `zigame check` error.
Tests: `src/assets/gltf_uri_tests.zig` (every escape form, through the loader
and through a resolver that must never be asked), `src/ops/asset_ops_tests.zig`
(`asset add`), `src/project/project_tests.zig` (`check`), and the `gltf` fuzz
target, whose resolver fails the run if it is ever handed a path outside the
folder (the seeds are `tests/fuzz/gltf/repro-uri-*.gltf`).

**Every other path a file names stays in the project too** — a scene, a screen,
a material file or a sidecar is as much a stranger's file as a model. Each reader
goes through one of three doors: `Project.resolve` (scene, prefab, screen, font,
icon, sidecar and golden reads; an absolute path must start with the root and
may not climb back out with `..`), `asset_path.normalize` +
`escapesProject` (the renderer's cache: meshes, textures, material files and
their texture slots, tile maps, the sky; `escapesProject` refuses `..`, an
absolute path, a drive and a NUL), or `asset_path.joinUnder` for a reader that
holds only a root (a screen `Image`'s texture in `gpu/hud_dvui.zig`, the
physics' `Tilemap.map` and `Collider.mesh`). The audio engine and the script
loader join under the project themselves and refuse `..`; a save slot and a
snapshot are names, never paths (`save.slotIsValid`, no `/ \ :`); a project has
no `strings.json` includes. ⚠ A new reader takes one of the three doors, never a bare
`std.fs.path.join(root, field)`. Three readers used a
bare join before and read files next to the project — the HUD's `Image`, the
physics' tile map and collider mesh — and a `<root>/../x` absolute path passed
`Project.resolve`; each has a fail-first test (`hud_render_tests.zig`,
`tile_colliders_tests.zig`, `mesh_shapes_tests.zig`, `project_tests.zig`).

### The dedupe rule

**The same bytes are imported once.** `import_asset` hashes the file (SHA-256)
and walks `assets/` for one of the same size and hash; a match returns the path
that is already there and copies nothing (`deduplicated: true`, and the CLI says
"already in the project"). Two drops of the same crate are one file with two
users, never `crate.glb` and `crate_2.glb`.

**A name never overwrites.** When the name is taken by *different* bytes the
copy becomes `crate_2.glb`, `crate_3.glb`, and so on. The name itself is the
source's, reduced to `A-Z a-z 0-9 . - _` with runs of anything else collapsed to
one `_`, leading dots removed (a copy is never a hidden file) and the extension
lower-cased.

### What each kind becomes

Nothing is spawned unless you give `--at` (a world position) or `--onto` (an
entity). Import with neither and you have copied a file, which is sometimes
exactly what you wanted.

| Kind | `--onto <id>` | `--at x,y,z` |
| --- | --- | --- |
| texture | the entity's `Material.base_color_texture` | a `Sprite` under an **orthographic** camera, a textured `plane` under a perspective one |
| model | the entity's `MeshRenderer.mesh` | a new entity with a `MeshRenderer`, **standing on** the point |
| sound | the entity's `AudioSource.clip` | a new entity with an `AudioSource` |
| font | — | — (a font is registered in `project.json`; it has no entity) |
| hdri | the scene's sky | the scene's sky — either way the `Environment` gets `sky: hdri` and the path, and is made on an entity called `Environment` when the scene has none. Where it was dropped does not matter: a sky is the scene's, not an entity's. The checkpoint says `edit: Set the sky to dusk.hdr`. Without either, the file is only copied and a warning names the `set_environment` call that wears it; a panorama that is not 2:1 imports with a warning that it will look stretched. |

"Standing on the point" is literal: the model's own bounds decide the lift, so a
mesh whose origin is its middle is not left half buried. A detected sprite sheet
sets the new `Sprite`'s `frames` as well.

### The units rule

glTF is metres by the spec; a good deal of the world exports centimetres (every
Khronos sample, most DCC pipelines) or millimetres (CAD). The importer measures
the model's own bounds and picks the unit that makes it a plausible object:

| Largest extent | Read as | Scale |
| --- | --- | --- |
| ≤ 100 | metres | 1 |
| 100 … 1000 | centimetres | 0.01 |
| > 1000 | millimetres | 0.001 |

and **says which it assumed** in the import's warnings. A ladder rather than one
threshold because both units turn up: treating the 140-unit Khronos Fox as
millimetres would deliver a 14 cm fox — technically scaled, visibly wrong.

**The ladder's answer goes into the file's sidecar** (`"scale": 0.01`, below),
so every use of the model is metres: the entity a drop makes (at scale 1), a
`MeshRenderer` the agent writes by hand, a prefab, a script. Until 2026-10-10 it
went on the new entity's `Transform.scale` only, and the baseline run
(docs/GAME_QUALITY.md, shortfall 5) imported the Fox with no drop point, named
it from a `MeshRenderer` of its own and got a fox a hundred times too big
(`asset_ops_tests.zig` → "import_asset writes a centimetre model's scale into its
sidecar"). **`fit_height`** (metres, on `import_asset`, `import_assets` and
`fetch_asset`) writes the scale that stands the model that tall instead — the
ladder's answer is a unit, `fit_height` is a size ("a little fox, half a metre
tall"). Every answer reports the model's size **as it loads** (`size_m`), so the
caller knows what it got without measuring.

A file **already in the project** keeps the scale it has (entities may already be
sized against it) unless `fit_height` asks again; a deduplicated file with no
sidecar still gets the ladder on the entity a drop makes, as before. The importer
measures a model as it will LOAD (`import.Info.withImport`), so a model whose
sidecar already brought it to metres arrives at scale 1 on the next drop rather
than a hundred times too small. The `/assets` sheet's thumbnail frames it the
same way (`import.inspectInProject`).

## FBX and OBJ

`import_asset`, `import_assets`, `fetch_asset`, `zigame asset add` and a drop on
the picture take `.fbx` (binary or ASCII) and `.obj` (with its `.mtl`). Each is
turned into a `.glb` while it is imported, and **the `.glb` is what the project
keeps**: the game, the browser and a packaged game read glTF and nothing else.
The original stays where it was; import it again after changing it and the same
`.glb` is replaced ("A file an import converts", above).

ufbx reads the files (`vendor/ufbx`, its `PORTING.md`), `assets/fbx*.zig` builds
the model and `assets/glb_writer.zig` writes it. The core layer, the browser build
and `zigame-server` never link them: `src/main.zig` hands the reader to the import
doors through `assets/model_convert.zig`. Blender is not needed. ufbx's small vectors
(`ufbx_vec2`, `ufbx_vec3`, `ufbx_quat`) never go through a call by value: on arm64 they
arrive as other numbers, so `assets/fbx_vector.zig` does that maths, and a test fails on
every system when such a call comes back. A packaged desktop
game is the `zigame` program itself, so the reader is in its bytes too, where nothing
calls it: 0.69 MB of code and data (the ReleaseFast file on Linux, which carries debug
information, grew by 3.0 MB to 209 MB).

**What comes across**

- Meshes with their normals, UVs and vertex colours, one primitive per material;
  missing normals are worked out. Vertex colours are kept as `COLOR_0`, which an
  `Outline` and a custom shader read; nothing tints a plain model by them.
- The node hierarchy, with the names, so `crate.glb#Lid` works. Pivots and
  FBX's inheritance modes are worked into it.
- **Metres and +Y up.** An FBX says what its unit and its axes are, so it is
  converted exactly and never guessed at: a building of 15 000 cm is 150 m. An OBJ
  says neither, so its size goes through "The units rule" like a `.glb`'s.
- Materials, as base colour, metallic, roughness, emissive, cut-out and
  double-sided. FBX's older Phong and Lambert and an `.mtl`'s `Ns` have a highlight
  instead of a roughness; it is worked out from the highlight's size and strength.
- The base colour's texture: held in the file, beside the model at the path it
  names, or by its file name in the folders kits use (`textures/`, `maps/`,
  `<model>.fbm/` …). TGA and BMP are written again as PNG. A loose model's texture
  goes inside the `.glb`; a kit's stays one file that its models share. A texture
  that isn't there is a warning that names it.
- Skins with up to four weights a vertex, up to 256 bones a mesh; morph targets
  with their names, every one the file has.
- Clips, baked to keys at 30 a second with the needless ones taken out. They are
  named as a game would play them: Blender's `Armature|Walk` is `Walk`, and the
  only clip of `dance.fbx` is `dance` when the file calls it `mixamo.com` or
  `Take 001`. Blender can write a motion twice, as its strip (`Walk`) and as its
  action (`Armature|Walk`): where the two are equal it comes in once. With several
  strips Blender mixes the others into each action, so those differ and all come in.
  A file of only bones and a clip imports too.

**What doesn't** is said in one line: lights, cameras, curves and NURBS, hidden
meshes, Unreal's collision meshes (`UCX_` and the like), every level of detail but
the first, constraints, geometry caches. Normal, roughness, metallic, occlusion and
emissive maps are named in the same line, because the engine reads those from a
`Material`, not from a model. A kit's own copies of them come in with its textures.

**In a kit** each model is taken once. Where a kit ships the same one in several
formats (`GLB format/block.glb`, `FBX format/block.fbx`), the `.glb` is taken, then
the `.fbx`, then the `.obj`, and the others are counted in one line.

**A stranger's file.** ufbx is built with no way to open a file. Textures and the
`.mtl` are read only from the model's own folder, through the rule glTF's external
files follow (above). A file may hold at most 256 MB, 16 384 nodes and 5 million
triangles, and may take at most 1 GB to read, whatever sizes it claims; a texture at
most 8192 x 8192. The `.glb` is read back by the engine's own reader before it is
kept.

## Compressed models

Models from the web are often packed to load faster there: Draco geometry from
Blender and Google's tools, meshopt buffers from gltfpack, KTX2 or WebP pictures.
The engine reads none of these while a game runs. The import doors rewrite such a
model **once, as a plain `.glb`**, so the game, the browser build and a packaged
game unpack nothing. The answer says what the file held:

```
robot.glb held Draco geometry and WebP textures, which the import rewrote as plain glTF
```

| What a model uses | What it becomes |
| --- | --- |
| `KHR_draco_mesh_compression` | ordinary vertex and index data, skins and morph targets included |
| `EXT_meshopt_compression`, `KHR_meshopt_compression` | ordinary buffers, filters undone |
| `KHR_texture_basisu` (KTX2: ETC1S and UASTC, with or without Zstd) | PNG |
| `EXT_texture_webp` (lossy, lossless, alpha) | PNG |
| triangle strips and fans | triangles |
| `EXT_mesh_gpu_instancing` | a node for each copy, at most 65 536 |
| more than four bones to a vertex | the four that pull hardest, sharing the whole weight |

Unpacking gives back what the file holds, not what it was made from: a WebP of
quality 75 stays that good. A texture that also has a PNG copy keeps that copy. The
`.glb` is bigger than the file it came from, because nothing in it is packed. A loose model's
pictures go inside it; a kit's picture that is a file stays one file that its models share
(`atlas.webp` becomes `atlas.png`).

**A model that is in the project already**, put there by hand or by a download, is
converted where it is. `zigame check` names it and the command:

```
zigame asset ./mygame add ./mygame/assets/props/robot.glb
```

It keeps its path and its import settings, so whatever uses it goes on using it. With
a checkpoint (the default), the packed file is in the project's history first. A
`.gltf` stays a `.gltf`, its data in `<name>.plain.bin` beside it; what it used
before is left there for you to delete.

The decoders are zigame's own, in Zig, under `assets/compressed/`
(`convert.zig` rewrites the model; each decoder was compared with the format's
reference one: `PORTING.md` there has the numbers). `compressed/at_import.zig` is
what the doors call. The browser build leaves them out; a packaged desktop game is a
copy of the zigame executable (docs/PACKAGING.md), so it carries them and never
uses them. **A stranger's file:** every length is checked before it is
used, and one import may unpack at most 2 GB, whatever sizes the file claims. A
file that is cut short or lies is refused in words, with the part that is wrong,
and so is one of two sizes (a WebP whose canvas is not as large as its picture).

## Lights in a model

A glTF can hold lights (`KHR_lights_punctual`, what Blender writes with **Punctual
Lights** on). When `import_asset` is told where the model stands (`--at`, `at`, a drop on the
picture), each one becomes a `Light` entity under the model's, where the file has
it and pointing its way (`assets/gltf_lights.zig`, `ops/model_lights.zig`):

- A **point** and a **spot** keep their colour, range and cone. One with no range reaches as
  far as it still shows, between 1 and 200 m.
- A **sun** comes only into a scene that has none; the answer says when it was left out.
- glTF measures light in lux and candela. Those are divided by 683, which is what
  Blender multiplied by, so a sun of strength 3 in Blender is a `Light` of intensity 3. A file
  whose sun is under 20 and whose lamps are under 100 gave plain numbers, and they are kept.
- At most 16 come, the most children an entity has. An import with no place, and a
  kit, bring none; the first says how many the file holds.

## Importing a kit

Real games are made from kits — a Kenney or Quaternius pack, a Poly Haven download,
a folder of sounds — and the baseline run spent 47 of its 163 tool calls bringing
one in a file and a checkpoint at a time (docs/GAME_QUALITY.md, shortfall 2).
`import_assets` takes **many files, a folder or a `.zip`** in one call and makes
**one** `edit:` checkpoint (`assets/import_kit.zig`, `ops/asset_ops.zig`):

```
zigame asset . add ~/Downloads/kenney_platformer-kit.zip --kinds model --license CC0 --author Kenney
  model        2516  assets/kenney_platformer-kit/block.glb  1.00 x 1.00 x 1.00 m
  texture      1032  assets/kenney_platformer-kit/Textures/colormap.png  (a model's own file)
  skipped kenney_platformer-kit: 44 *.fbx file(s): the kit has the same models as .glb, which say more
  note: assets/kenney_platformer-kit/: licence CC0-1.0, read from the kit's License.txt
  credited assets/kenney_platformer-kit/ in credits.json
```

**The layout.** A folder or an archive is a kit. Its files land under
`assets/<kit>/` — the folder's name, the archive's single top folder or its file
name, made safe (`import.sanitizeStem`), or the caller's `into` (`kits/nature`) —
**keeping the kit's own relative paths**, which is what keeps a Kenney GLB's
external `Textures/colormap.png` resolving beside it, **minus the folders every
taken file shares**: the GLBs of `Models/GLB format/` land as
`assets/<kit>/block.glb`, not three folders deep (a component names a file in 128
bytes; a path past 127 is warned about). A loose file lands where `import_asset`
puts it, `assets/<kind>/<name>`, or under `into`. `within` (`Models/GLB format`)
takes one folder of a kit.

**What is taken.** Every file whose extension the engine imports, of the kinds
asked for (`kinds`: `model,texture,sound,font,hdri`; every kind by default) — and
**every file a taken model names** (a `.bin`, a texture) whatever its kind,
because the model does not load without it. Each taken file is proven to be its
kind as `import_asset` proves it; a model is parsed with its own files read out of
the kit (a resolver over the folder or the archive), so a model naming a texture
the kit lacks is skipped with the loader's sentence rather than imported broken.
An FBX or an OBJ becomes a `.glb` first ("FBX and OBJ"). `.blend`, previews of
kinds not asked for and anything else are listed as skipped, one line per
extension, with the reason. Dot files and `__MACOSX/` are never a kit's files.

**Nothing twice, nothing overwritten.** A file whose bytes the project already
holds anywhere under `assets/` is not copied — its path is reported, as
`import_asset`'s dedupe does — unless a model needs it at its own relative path;
a model's file is written only when a model that names it was written. A kit
folder that would overwrite **different** bytes moves to `assets/<kit>_2/`, so the
same kit imported twice lands in the same folder and writes nothing, and two kits
of one name never mix their colour maps. Two files of one call that would land on
one path (names differing only in case are one file on Windows and macOS) keep
the first.

**Decided, and written down.** A model in centimetres or millimetres, or one the
caller gave a `fit_height`, gets its scale in its sidecar ("The units rule"); a
texture with a sprite sheet's gutters gets its grid; a font is registered in
`project.json` (unless the name already means another file). **A kit's own licence
file** — `License.txt`, `LICENSE`, `licence.md`, `COPYING` — is read: when it names
exactly one licence (by its URL or its name: Kenney's and Quaternius' say
"Creative Commons Zero, CC0" and link creativecommons.org/publicdomain/zero) and
the caller gave none, that licence is recorded on the kit's folder, with a note
saying where it was read; a licence file naming several, or none zigame knows, is
a note asking for `credit_asset`.

**The archive is a stranger's file** (`assets/zip_reader.zig`, read from memory):
a name that is absolute, names a drive or a scheme (`:`), climbs out with `..`,
holds a `.` or empty segment, a control byte, a segment ending in a dot or a space,
or is not UTF-8 refuses the **whole** archive with the entry named — the rule
`gltf.externalPath` holds a model's URIs to — and so do two entries with one name.
At most 20,000 entries declaring 2 GB inflated, one entry at most `gltf.max_file_bytes`,
and at most 1 GB read by one import (`import_kit.max_kit_bytes`);
an entry must inflate to exactly its declared size (one byte more is a zip bomb's
lie) and match its CRC-32; every offset is checked as "does it fit in what is
left" (`util/span.zig`). Stored and deflated entries; ZIP64, encryption and split
archives are refused in a sentence. Fuzz target `zip`.

A refusal of the whole call — a source that does not exist, an archive refused, a
kind or a licence zigame does not know, `into` or `within` that climbs out — is an
**answer** (`refused`), not an error, so its words reach the agent; a file that
could not come in is a `skipped` line. Tests: `assets/import_kit_tests.zig`,
`assets/zip_reader_tests.zig`, `ops/asset_kit_ops_tests.zig`.

## Fetching from the web

The baseline agent found the right CC0 assets and had to `curl` them into a
scratch folder, tracking licences in its head (shortfall 1). `fetch_asset`
downloads **one `https://` URL** — a file, or a `.zip` of a kit — and imports it
exactly as `import_assets` does, in one checkpoint:

```
zigame asset . fetch https://kenney.nl/media/pages/assets/platformer-kit/…/kenney_platformer-kit.zip --kinds model
```

- **The person is asked first.** The MCP tool is `requires_user_interaction`, so
  the agent's call goes through the approval card (Always allow can
  remember it); `/fetch_asset` asks on the same card. The CLI command is the
  person's own, so typing it is the yes. It is a network path started by a
  person's action — docs/PRIVACY.md lists it.
- **HTTPS only**, through the engine's one HTTP client (`update.HttpFetcher`,
  `user-agent: zigame-assets/1`, a 10-minute budget); at most 512 MB
  (`asset_ops.Host.max_download_bytes`), held in memory and never written past
  the cap.
- **What it is**: the URL's last path segment, percent-decoded, query and
  fragment dropped; a URL that names no kind (`…/download`) is named by its bytes
  (`PK` is a ZIP, the PNG, JPEG and glTF magics, `OggS`, `RIFF…WAVE`, `#?RADIANCE`, the
  font tags). Bytes that are none of these — an HTML error page — are refused.
- **Recorded**: the URL becomes the credit's `source` unless the caller gave one,
  so a downloaded file always says where it came from.
- **Tests never reach the network.** The fetcher is `Session.asset_host.fetcher`;
  null is the real one — except in a test build, where null refuses ("a test build
  never reaches the network"), so a test that forgets its fake downloads nothing.
  ⚠ Hand every fetch test a fake fetcher.
- **A refusal is an answer** (`refused`), never an error, as for `import_assets`: a
  URL that is not `https://`, a licence or kind zigame does not know, bytes that are
  no asset — the words reach the agent and the person, not only the log.

The download runs on the session's thread, so a big kit holds the editor for as
long as it takes (as `blender_run` does); a background download with a progress
card is listed under "What is left".

## Tripo (on the person's own account)

**Tripo is opt-in, one approved step at a time.** Blender stays the default path. The
agent offers Tripo once, in one sentence with what it costs, where it would do the job
better: a model of a picture of yours, a realistic or organic figure, or a result from
Blender that isn't good enough. It goes on without Tripo until you say yes, and keeps your
answer under "Decisions" in the project's `DESIGN.md` (`- Tripo: no`), so it is never
offered again there; change the line and it counts. A `yes` there may have come with
somebody else's project, so the agent is told to ask you before it spends. Every call is on your own Tripo
account and key — zigame holds no account and proxies nothing (`src/tripo/`,
`src/ops/tripo_ops.zig`; the `tripo` recipe in `project/agent_recipes.zig` says the same
to the agent).

- **Linking** is the person's API key, set in Settings → Art tools
  (a field that shows a dot per character) or with `zigame tripo
  key set` (read from the terminal, not echoed) into `tripo.json` beside `signing.json` in zigame's
  per-user config folder, mode 0600 on POSIX (`tripo/key.zig`). Never in a
  project, never printed or logged, never a tool: `status` says set or not set,
  `clear` deletes it. The key and the credits it spends belong to Tripo's developer
  platform; the credits of a plan on Tripo's website are others and do not count.
- **Workflows are presets written as data** (`tripo/presets.zig`); a call may
  override any option (`model`, `quad`, `face_limit`, `texture`, `pbr`,
  `texture_quality`):

  | Preset | Pictures | Model | Options | Expected credits |
  | --- | --- | --- | --- | --- |
  | `prop` | one | `v3.1-20260211` | 10k faces, standard texture, PBR, to scale | about 60 |
  | `character` | a four-view sheet, or 2–4 views | `P2-20260801` | quads, 20k faces, detailed texture, PBR | about 300 |
  | `character_part` | the views of a sheet the parts share | `P2-20260801` | quads, 8k faces, standard texture, PBR | about 250 |

  Tripo publishes no price per option, so a preset's figure is an estimate until
  the project has run a job of it; then that job's `credits_consumed` is used.
- **The steps**, each one op, one MCP tool and one `zigame tripo <dir> …` command:
  1. `tripo_check` — free, local, read-only: each picture's size and
     transparency (PNG measured; JPEG and WebP sent with a warning), a sheet cut
     into its four views and the views held to one height and scale (CharLab's
     `split_views.py` and `ref_check.py` rules), the plan (what is sent, the
     options, the expected credits), the budget left, whether a key is set, and
     the `summary` the approval card will show. The MCP answer also carries the
     picture it would send as an image (the sheet, else the image, else the
     first view; a PNG inside the project, at most 3 MiB and 8000 px a side), so
     the chat shows the person what the credits would be spent on.
  2. `tripo_generate` — the one paid step. The tool is
     `requires_user_interaction`, so the person's yes comes on the approval card,
     which shows the `summary`; a summary that is not the plan's own, a problem
     the check found, no key or a spent budget is refused. It uploads each
     picture (`POST /v3/files`), creates the task (`image-to-model` or
     `multiview-to-model`) and writes `art/tripo/<job>/job.json`. The CLI prints
     the plan and asks the person to type `yes`.
  3. `tripo_poll` — one `GET /v3/tasks/{id}`; writes nothing; says when to look
     again (3 s growing to 20 s) and times out after 15 minutes (the task may
     still finish; poll again later).
  4. `tripo_download` — the model (`<job>.glb`, or `<job>.fbx` for quads) and
     Tripo's picture of it into the job's folder, `job.json` brought up to date;
     a failed, refused or expired task is recorded with why, and stops counting
     against the budget. Downloads go to the CDN with no key.
  5. `tripo_clean` — free, on this machine: one headless Blender job
     (`--disable-autoexec`, the engine's `src/tripo/clean.py`) imports the
     download into an empty scene, bakes its transforms (a file in centimetres
     becomes metres), turns it (`turn_degrees`) and sizes it (`height`) when
     asked, puts the pivot at its feet, welds vertices closer than 0.01 mm (a
     GLB's seam splits), and writes `art/tripo/<job>/clean/<job>.glb` and
     `art/tripo/<job>/<job>.blend`, the quads kept there for `art_check_mesh`.
     The engine reads the GLB back before the job is recorded `cleaned`. Free
     steps run unasked so the tool is `mutates` but not
     `requires_user_interaction`.
     Then **the cleaned model is drawn the engine's way before it is imported**
     (each result is shown before the next step): `render_asset`'s
     own renderer and studio, from `three_quarter`, `front`, `left` and `back`
     at 384 px, into `.zigame/captures/views/tripo-<job>/` (`<view>.png` and the
     labelled `sheet.png`). The answer's `views` names them and its `path` is
     the sheet; the MCP tool also carries the sheet as an image, so the agent
     sees it and the chat shows it as a picture card. With no GPU the clean
     still succeeds, and `views.refused` says why nothing was drawn.
  6. `tripo_import` — the GLB `tripo_clean` made, else the download (GLB or FBX),
     through `import_assets` into `assets/models/tripo/` (or
     `into`), credited "generated with Tripo", licence `custom`, with the terms
     `job.json` records as the attribution: the person writes there what their
     plan allows before the model ships.

  `tripo_jobs` lists every job, the presets, the budget and what is spent.
- **In the editor the network steps run in the background**
  (`src/ops/tripo_background.zig`), so a 20 MB upload or a minutes-long
  generation never holds the frame. Each step (the send: balance, uploads,
  creation; one poll; the download) runs on its own thread with its own `Io`
  and touches no Session; the chat pane steps the jobs once a frame and folds
  each finished step in on the Session's thread, writing the same `job.json`,
  files and checkpoint as the step run in line. `tripo_generate` answers at once
  (no `task_id` yet; `next` says so); the job then polls Tripo itself at the
  same pace (3 s growing to 20 s, by `Session.tripo_host.now` or the clock) and
  stops at the same 15 minutes. `tripo_poll` answers from the job (`running`,
  no call: "no need to poll"), and looks once more only at a job at rest after
  a refusal or the 15 minutes; `tripo_download` starts the download, or queues
  it until Tripo has finished. While a job is sent, its expected credits count
  against the budget and a second job of its name is a problem. The chat shows
  one **Tripo card** per job with a
  Cancel: before the task is created nothing is spent; after, zigame only
  stops asking (it cannot refund what Tripo holds). The agent's next turn is
  told once, in its context block, each job that came to rest
  (`Jobs.writeNews`). Closing the editor waits for a send under way, so the
  task Tripo created is recorded. **Without the editor** (`zigame tripo`,
  `zigame mcp`, a test) each op runs its one step in line and answers as
  before; the CLI prints each step as it starts ("uploading … (1 of 4)",
  "creating the task", "downloading the model"). A single-threaded build (the
  browser game) never reaches a spawn.
- **The budget** is the project's own cap, `art/tripo/budget.json`
  (`{"credits": N}`), 500 credits until the person names one. Only the person sets it
  (`zigame tripo <dir> budget N`); `tripo_generate` refuses a job whose expected
  cost is more than what is left, and says so. A budget or a job of the project
  that cannot be read (broken, or a newer zigame's) stops every send, as nobody
  can say what is left: `tripo_check`, `tripo_jobs` (`unread`) and `zigame check`
  name the file and why.
- **A refusal is an answer**, never an error, with its sentence for the person:
  no key; a key Tripo refuses (401); too few credits on the account (403, code
  2010); a rate or concurrency limit (429); a picture Tripo will not take (code
  2008); a failed, cancelled or expired task; no answer in time; an answer its
  docs do not describe.
- **A quad model comes back as FBX** (Tripo's docs: `quad` forces FBX), and
  `tripo_import` takes it: it becomes a `.glb` like any other ("FBX and OBJ", above),
  skeleton and clips included, with no Blender. `tripo_clean` is for the rest: it welds
  the seams, stands the model on its feet and keeps the quads in a `.blend`.
- **Tests never reach Tripo.** `src/tripo/fake_tripo.zig` is a fake server behind
  `Session.asset_host.fetcher`, the seam `fetch_asset` uses, extended for a
  POST with JSON or a multipart upload and a bearer header (`update.Fetcher.send`).
  `Session.tripo_host` names the key file, the base URL and the clock; a test
  build reads no key unless its test names a file in its sandbox. The fake can
  answer a slow task's percent per poll (`progresses`) and hold every call
  (`hold`) so a test sees a background step under way. The tests:
  `src/tripo/*_tests.zig`, `src/ops/tripo_ops_tests.zig`,
  `src/ops/tripo_background_tests.zig`, `src/editor/tripo_card_tests.zig`,
  `src/ops/tripo_fbx_tests.zig` (a character's FBX, with the reader the engine tier has),
  `src/ops/tripo_clean_tests.zig` (the fake Blender end to end, and real
  Blender on a centimetre FBX and a seamed GLB when one is installed),
  `src/mcp/tripo_tools_tests.zig`, `src/cli/tripo_command_tests.zig`; the
  cleaned model's views in pixels in `src/ops/asset_render_gpu_tests.zig`.

## Credits and licences

**Where an asset came from, and on what terms**, is a project file:
`credits.json` at the project root (`assets/credits.zig`):

```json
{
  "credits": [
    { "path": "assets/kenney_platformer-kit/", "title": "Platformer Kit", "author": "Kenney",
      "source": "https://kenney.nl/assets/platformer-kit", "license": "CC0-1.0" },
    { "path": "assets/models/fox.glb", "author": "PixelMannen, tomkranis",
      "source": "https://github.com/KhronosGroup/glTF-Sample-Assets/tree/main/Models/Fox",
      "license": "CC-BY-4.0", "attribution": "\"Fox\" by PixelMannen (model) and tomkranis (rig and animation), CC BY 4.0" }
  ]
}
```

- A record names **a file, or a folder** (its path ends in `/`) and covers every
  file under it — a kit is one record. A file's own record wins over its folder's,
  and the deepest folder over a shallower one (`Credits.covering`).
- **Licences** are stored by SPDX id and accepted in the spellings people type
  (`CC0`, `CC BY 4.0`, `cc-by-4.0`, `OFL`): `CC0-1.0`, `CC-BY-3.0`, `CC-BY-4.0`,
  `CC-BY-SA-3.0`, `CC-BY-SA-4.0`, `CC-BY-NC-3.0`, `CC-BY-NC-4.0`,
  `CC-BY-NC-SA-4.0`, `OFL-1.1`, `MIT`, `Apache-2.0`, `public-domain`, `own` (made
  for this game) and `custom` (terms in `attribution`). An unversioned `CC-BY` is
  refused — 2.0, 3.0 and 4.0 differ — and so is a licence zigame does not list.
- The format is strict like a sidecar: an unknown key (`licence`), a path outside
  `assets/`, the same path twice, a field with a line break are refused with the
  record named. Fuzz target `credits`.
- **`CREDITS.md`** is generated from it — one section per record: the files, who
  made them, where from, the licence's name and link, the attribution — whenever an
  op writes `credits.json`, and again **beside the executable of every packaged
  game** (`zigame build`, docs/PACKAGING.md), so the people a CC-BY licence asks
  you to credit are credited to whoever plays it. A project that credits nothing
  carries neither file.
- **Written by**: the credit fields of `import_asset`, `import_assets` and
  `fetch_asset` (on each kit folder, or each loose file); the licence a kit's own
  licence file names; `credit_asset` (set or merge one record — a later author
  keeps the licence an import recorded — or `--remove` it; `--refresh` writes
  `CREDITS.md` again after a hand edit); and `remove_asset` forgets a deleted file's
  own record (a folder's stays). `make_sound` and `make_music` record every file they make
  as `own` ("Made for this game"), with the recipe in words as its source ("Made assets"
  below). A bundled font copied in records its folder under `OFL-1.1` with its designer
  and source ("Bundled fonts" below).
- **`zigame check`** warns about a record whose licence asks for attribution
  (CC-BY, CC-BY-SA, OFL, MIT, Apache, custom) and has no author or attribution, a
  non-commercial licence (the game cannot be sold), a record with no licence, one
  naming nothing in the project, and a `CREDITS.md` that is not what
  `credits.json` generates; a `credits.json` that does not parse is an error.
- **`list_assets`** (and `zigame asset ls`, the `/assets` sheet's data) answers each
  file's licence, author and source from the record that covers it. The MCP tool does so
  with `detail: true`, and with it the first place that names the file (`used_in`). By default
  it answers the counts (`unused`, `may_be_used` and `uncredited` among them) and a page of paths.
- **In the game**: a `Credits` widget on a credits screen shows one line per record
  — its attribution when it has one, else "Title by Author (licence)" — so a kit
  imported tomorrow is credited on screen tomorrow (docs/UI.md -> "Credits"). A
  template's `credits.json` gets its `CREDITS.md` written in the new project's name
  when `zigame new` lays it down.

Why not the import sidecar: every loader reads a sidecar, and a sidecar is
deleted when its settings go back to the defaults — a licence is neither a setting
nor something a reset may drop — and a kit shares one licence. Why not
`project.json`: the where-used scan reads it, so a credited file would never count
as unused.

## Made assets

A file the engine made — a sound effect from `make_sound`, a music loop from `make_music`
(docs/AUDIO.md → "Making sounds and music") — carries a second sidecar,
`<file>.recipe.json`: every parameter it was made from, the preset and seed or the mood, the
generator's version and the made file's size and SHA-256 (`sound_design/recipe.zig`). It is how
the file is made again with a change (`from`), and it is strict like the import sidecar (an
unknown key, a value out of range or of the wrong type is an error that names it). No loader
reads it: the WAV beside it is the asset, and a track's loop point is in its ordinary import
sidecar.

- **Credited as made for this game**: licence `own`, the recipe in words as its source
  (`made with zigame's make_sound (jump, seed 2)`), so `CREDITS.md` and a game's credits
  screen list it with everything else — and a person can still `credit_asset` over it.
- **Never over a person's file**: a path that holds a file with no recipe beside it is
  refused; a made one is written in place (`remade`).
- `list_assets` (`zigame asset ls`, `/assets`) reports the file as `made` and never lists its
  recipe as an asset; `zigame asset rm` deletes the recipe with its file.
- `zigame check`: a recipe that does not parse is an error; a recipe whose file is gone, a
  file that is no longer what its recipe made (a hand edit or a replacement — making it again
  would throw that away) and a recipe from another generator version are warnings.

**A texture the engine draws** (`make_texture`, `zigame texture`, `/make_texture`;
`ops/texture_ops.zig`): a square PNG, 8–512 px, of one shape — `dot`, `star` (2–12 points, the
first straight up), `ring`, `gradient` (opaque at the top, clear at the bottom) or `puff` (a
soft noisy blob, the same for the same `seed`) — with `softness` 0 (a hard edge, still smooth
over a pixel) to 1 (a fade from the centre). The shape is the alpha and `color` is every
pixel's RGB, so a filtered edge never darkens: a particle's `texture`, a glow, a pickup's
sparkle, a sky band, made in a millisecond with nothing fetched. It goes to
`assets/textures/<shape>.png` (then `_2`, `_3`) or a `path` under `assets/`, the renderer
forgets any older copy, and it is credited like a made sound (`made with zigame's make_texture
(star, 5 points, 64 px)`), with one checkpoint. It has no recipe file: the credit is how a made
one is known, so a path whose credit is not `make_texture`'s is the person's and is refused.
The answer says how much of the square the shape covers, so an agent that cannot see the
picture knows a dot from an empty square.

## Import settings

`assets/<file>.import.json` is how one asset is read. It is **optional and
sparse**: it exists only when something differs from a default, and it holds
only the keys that differ, so an asset with no sidecar behaves exactly as it did
before the format existed. Setting everything back to the defaults deletes the
file rather than leaving one that says nothing.

```json
{
  "filter": "nearest",
  "mipmaps": false,
  "sprite_sheet": { "columns": 4, "rows": 2 }
}
```

| Key | Values | Default | What it does |
| --- | --- | --- | --- |
| `color_space` | `auto` `srgb` `linear` | `auto` | `auto` lets the slot decide (base colour and emissive sRGB, metallic-roughness and normals linear). Force it when a file holds *numbers* the engine would otherwise gamma-decode. |
| `filter` | `linear` `nearest` | `linear` | The sampler every **material** use gets. `Sprite.filter`/`Tilemap.filter` are per-use and override it unless they say `auto` (their default). |
| `mipmaps` | `true` `false` | `true` | Build the mip chain on load. Off for pixel art and sprite sheets, where a mip is bleed rather than detail. ⚠ Leave it on for a large `emissive_texture`: without its smaller sizes the whole mesh counts as glowing where light bounces ([RENDERING.md](RENDERING.md) → "What glows"). |
| `sprite_sheet` | `"auto"`, `"none"`, `{"columns": N, "rows": M}` | `"none"` | How the image is cut into cells. `auto` detects the grid from transparent gutters. |
| `scale` | a positive number | `1` | Uniform scale applied to a model when it loads — to the picture, its bounds and its colliders alike. |
| `up_axis` | `y` `z` | `y` | The axis the model file calls up; `z` stands a Z-up file upright. |
| `merge` | `true` `false` | `false` | Bake every node of the model into one mesh (one draw call). |
| `detail_levels` | `true` `false` | `true` | Draw the model with fewer triangles as the camera moves away ("Detail levels"). `false` draws all of them at any distance. |
| `compress` | `true` `false` | `true` | Keep the picture on the graphics card in a quarter of the memory where a material wears it ("Compressed textures"). `false` keeps its exact texels. |
| `loop_start` | seconds ≥ 0 | `0` | Where a looping clip restarts from. |
| `loop_end` | seconds ≥ 0 | `0` | Where a looping clip jumps back at; `0` is the end of the file. |
| `normalize` | `true` `false` | `false` | Bring the clip's peak to full scale, with one gain worked out when it first loads. |
| `source` | a file name | none | For a file an import converted: what the original was called. Written by the import; the engine does nothing with it. |
| `source_id` | 16 hex digits | none | Stands for the original's whole path, so importing it again replaces this file. Written by the import; take it out and the next import makes a new file. |

**A misspelt key is an error that names it**, not a silent no-op — that is the
whole reason the format is strict. `zigame check` validates every sidecar in the
project; a broken one at *load* time is one logged line and the asset loads with
the defaults, because a typo in a settings file must never stop an asset from
appearing at all. The JSON Schema is exported next to the component ones
(`.zigame/schema/import-settings.schema.json`).

**Sheet detection.** `"sprite_sheet": "auto"` reads the grid off the image's
**transparent gutters**: a column (or row) of fully transparent pixels separates
cells. The rule is deliberately strict — a wrong grid is worse than none,
because every frame then draws a slice of two cells — so it wants at least two
cells on one axis, every cell the same size on each axis, and real transparency.
Anything else answers "not a sheet". The importer runs it on every picture it brings
in and writes `{columns, rows}` plus `mipmaps: false` when it fires, with a
warning saying so.

`write` refuses what `parse` would refuse (`Settings.validate`: a scale of 0, a
loop that ends before it starts, a non-finite number) and leaves the file on
disk as it was, so a sidecar the editor wrote always loads.

### A picture longer than 8192 pixels

A texture is at most 8192 pixels on a side. A longer picture is halved, both sides together,
until it fits, in linear light like its mip levels (`assets/mip_chain.zig` `build`), and is drawn
from that copy: in a material, a model, a sprite, a tile map, on a game's screens and in the chat.
The file stays as it is.

- **What counts the picture's own pixels goes on doing so**: a tile map's `tile_size`, the
  `image_slice` of a `Panel`. A sprite sheet's cells are parts of the picture, so they stay too.
- **You are told**: by the import, by `zigame check` for a material's picture, and by one line in
  the log when its file is read, with the size it has and the size it is drawn from.
- **A long strip loses the most**: 16384x256 is drawn from 8192x128. Cut it into rows, or save it
  smaller.
- The copy is what is compressed, kept between runs and streamed ("Compressed textures"), and what
  it takes is what "Pictures that cost more than they show" counts.

### The model keys: `scale`, `up_axis`, `merge`

One function acts on them, `gltf.Model.applyImport`, and **every consumer of a
model's geometry calls it**: the renderer's cache (`assets/cache.zig`), `mesh`
and `convex` colliders (`physics/mesh_shapes.zig`), a `Breakable`'s pieces
(`physics/destruction.zig`), the importer's bounds and
the thumbnails (`assets/import.zig`), and `zigame check`. So what is drawn, what
collides and where a drop stands a model cannot disagree. **The editor's hit
tests too**: a click, a box select, `F`/`Home`, `End` and a file
dropped onto a model read the model's box as the renderer's cache measured it
(`assets/model_bounds.zig` keeps it on the entity as a hidden `MeshBounds`,
re-measured when the file or its sidecar changes) instead of a 0.75 m sphere
around the entity's origin —

- **`scale` and `up_axis`** are one matrix (`ImportOptions.rootMatrix`),
  composed onto every primitive's placement AFTER its own node transform:
  `vertex · node · root · entity`. `up_axis: "z"` is a quarter turn about X,
  −90°, so a point `(x, y, z)` of the file lands at `(x, z, −y)`: the file's +Z
  becomes the engine's +Y and Blender's forward (−Y) becomes +Z. The vertices
  themselves are not touched — a skinned mesh's inverse bind matrices are
  written against them — which is why it works on an animated model too.
- **`merge`** bakes every UNSKINNED primitive's node transform into its
  vertices (positions by the matrix; normals by its inverse transpose,
  renormalised; triangles re-wound where a node mirrors, so a mirrored copy
  still faces out) and concatenates them, in file order, into **one primitive
  named `merged`**: one vertex buffer, one draw call. It wears the material of
  the first primitive that has one — a file whose parts need different
  materials should not be merged. A skinned primitive is never merged (its
  vertices follow joints, not a node; baking would freeze it) and keeps its own
  draw. A `#Node` selector names nothing in a merged file, and `zigame check`
  says so, naming the setting: merge is for a file drawn whole.

### The sound keys: `loop_start`, `loop_end`, `normalize`

The mixer reads them when it loads a clip (`audio/engine.zig`); docs/AUDIO.md →
"Import settings" has the whole rule. In short: loop points matter only while
the sound loops — the file plays from the top once, then `loop_start` ..
`loop_end` repeats, sample-exact — and `normalize` multiplies every volume set
on the clip by `1 / peak`, worked out by decoding it once.

### When a sidecar changes

A sidecar edit — the card, an agent writing the file, a person in a text
editor — reaches everything that read it through the watcher's one door,
`Session.onAssetChanged`: the renderer drops the model or texture (the next
frame reloads it), the physics world drops the collision geometry built from the
model (the next body built from it — the next Play — uses the new shape; bodies
already simulating keep theirs until Stop), the physics kit forgets a
`Breakable`'s pieces (the next break measures them again), and the mixer drops
every sound playing the clip and builds it again on the next tick, from the top.

## Loading in the background

A big model or texture used to stall the frame that first named it: the
renderer's cache read the file, decoded it, built the mip chain and uploaded it
before the draw went on. The editor's preview and `zigame run`'s window now
load **in the background** (`AssetCache.Loading.background`):

- A lookup of something not loaded yet queues a job for the loader
  (`assets/loader.zig`) and answers "not yet" (`isPending`). The
  **frame never waits on a file.**
- The loader has one worker thread for every two cores, one to four, so a
  scene's models and textures decode side by side. They land in the order they
  finish.
- Everything CPU-side happens on those threads: the read, the picture's decode and its
  whole mip chain (`assets/mip_chain.zig`), the glTF parse with its sidecar
  applied and every image inside it decoded, a tile map's parse, a material
  file's, and the sidecar itself (`assets/decode.zig`). **The GPU upload happens
  on the render thread**, in `AssetCache.pump`, first thing every
  `WorldRenderer.render` — so every pointer a frame is handed was made between
  frames, on the thread that draws.
- Meanwhile the frame draws a **placeholder**: a model is a flat grey box
  (`world_renderer.placeholder_material`) over the box it is known to fill — the
  cache's last measurement of it, else the entity's `MeshBounds` if the editor
  measured it, else a 1 m box on the entity's origin; a texture slot binds the
  pipeline's own 1×1 white, the same neutral fallback an unset slot uses (so an
  untextured `MeshRenderer` is the default grey, a sprite a plain quad); a tile
  map or a material file is simply not drawn / not worn yet. Nothing about a
  load in flight is logged as a failure.
- **A model Blender is still making** is drawn the same way (`AssetCache.expect`, set by
  `ops/blender_background.zig`): its file is not there, and the box is the one its stage will
  about fill, until `invalidate` says the file has come. In every host, a synchronous one too.
- **A hot reload keeps the old asset on screen until the new one lands.**
  `invalidate` queues the reload and leaves the entry in place; the landing
  replaces it (dropping the bind groups that held the old views first). A
  saved picture never flashes a placeholder.
- `AssetCache.generation` moves when a background load lands, so what was
  derived from "not loaded yet" — a tile map's instance list, the editor's
  measured model box for hit tests — is rebuilt.
- **An `Environment`'s HDRI sky loads the same way, on a worker of its own**
  (`assets/sky_build.zig`, docs/RENDERING.md → "Environment"): the read, the
  Radiance decode and the whole image-based-lighting build happen off the
  frame, the maps are uploaded on the render thread by
  `EnvironmentMaps.pump`, and meanwhile the sky draws its own gradient — or
  the old sky, when the file on screen is the one reloading. Its own worker
  because a panorama's decode and convolution take a quarter of a second
  to seconds in Debug, and the models and textures queued behind it would
  wait as long. It reads through
  the same `AssetCache.reader` and follows the same switch, so everything in
  the next paragraph holds for it too (`gpu/environment_async_render_tests.zig`).

**Synchronous loading is the default and is what every deterministic host
uses**: every test, `zigame screenshot`, `bench`, a replay and the web build
(single-threaded; `setLoading(.background)` is a no-op there). A lookup reads,
decodes and uploads before it returns — through the same `decode.zig`
functions the loader's threads run, so a scene loaded at once and one loaded
behind its frames are **the same picture**
(`src/assets/sync_identity_tests.zig` draws three scenes both ways on one device,
and compares each with its recorded picture). And **a readback is always synchronous**: `gpu/headless.zig`
switches the renderer to it for that one render, so the agent's `screenshot`
through the editor's live preview renderer first claims every pending load, in
view or not (runs it right there if the worker has not started it, waits if it
has). It never captures a placeholder, nor the old look of a file that was just
edited; one that is broken or gone looks as it does in every frame after.

**Assets are not world state.** A load never writes the world; the one place
asset data reaches a `World` is the editor's hidden `MeshBounds` (hit tests),
which no registry, scene file or digest sees. `async_render_tests.zig` runs the
same ten frames with the model landing on frame 0 and on frame 5 and gets the
same `state_digest` every frame (and fails the moment a load writes a
registered field — checked by mutation).

⚠ **Background loading needs a thread-safe allocator** — the worker allocates
decoded pixels and models with the cache's own. Every host that turns it on
(`std.process.Init.gpa`, `smp_allocator`) passes one.

| Where | How it loads |
| --- | --- |
| the editor's preview (`editor/project_runtime.zig`, `preview_asset_loading`) | background |
| `zigame run`'s window (`runtime/standalone.zig`, `window_asset_loading`) | background |
| any readback: `screenshot`, `probe_pixels`, goldens, thumbnails | synchronous, for that render |
| tests, `bench`, `--replay`, `--headless`, the pane harness, the web build | synchronous |

The seam a test uses is `AssetCache.reader` (a `decode.Reader`): hand it a disk
that holds every read and the frames go on drawing
(`src/assets/async_render_tests.zig`).

## Made ready for the GPU

What a model file holds is not what a GPU draws fastest. As the renderer loads one it puts it
right, and nobody has to ask.

### The order of triangles and vertices

`assets/mesh_prepare.zig` (over `assets/mesh_order.zig`, meshoptimizer's algorithms written again
in Zig) arranges each mesh after it is parsed and the sidecar's keys are applied:

1. a vertex the file holds twice is kept once (equal in everything it carries, byte for byte);
2. triangles that share corners follow each other, so a corner the GPU has just shaded is used
   again;
3. vertices go in the order the triangles first ask for them.

- **The picture is the same one.** Every triangle keeps its corners and the corner it starts at,
  and a vertex's skin, colour and morph targets move with it (no pixel of a gallery of
  plain, skinned, inked and morphed models differs: `gpu/mesh_order_render_tests.zig`). Where two
  surfaces of one mesh cut through each other, a single sample can lie at the very same depth on
  both and show the one drawn first; another order tried here moved one such pixel by one level.
- **Some meshes keep the file's order**: one whose file says it is see-through, one with two
  triangles on the same three points, one where another order would save less than 3 % (a
  model made of boxes; a file `gltfpack` has been over), and one with so many triangles around a
  point that sorting them would take minutes (a broken or a hostile file, as a rule). An entity
  that makes a solid model see-through with its own `Material` blends the triangles in the
  arranged order.
- **Outward-facing triangles first**, meshoptimizer's order against overdraw, was measured and left
  out: 0.2 to 0.5 % fewer pixels for 3.4 % more vertices.
- **Only the renderer's copy.** Physics, the importer, `zigame asset` and the animation clips read
  the file's own order, so no digest moves. It takes three or four milliseconds
  for ten thousand triangles, on the loader's thread where loading is in the background.

Measured on the dense scene (docs/TESTING.md → "Targets") and Lamplighter at 1080p, vertices
shaded a frame:

| | `main` before | after | shadow before | after |
| --- | --- | --- | --- | --- |
| dense, from a street (12.7 M triangles) | 14.11 M | 9.83 M | 15.25 M | 10.64 M |
| dense, from a hill (18.6 M) | 20.48 M | 14.19 M | 21.68 M | 14.99 M |
| Lamplighter (0.15 M) | 0.213 M | 0.129 M | 1.112 M | 0.607 M |

### Detail levels

A model far away covers few pixels and needs few triangles. For each mesh of 300 triangles or more
up to six ordinary levels are made, each about half the one before. A `MeshRenderer` shows a
level where the difference is **less than one pixel** on this screen. Nobody sets a distance.

For `ModelScatter` and model rules in `TerrainScatter`, the model worker can add up to five
levels after these (`assets/scatter_levels.zig`). It groups vertices in a grid with 12, 8, 5, 3
or 2 cells along the longest side. Each cell keeps the source vertex nearest its centre of
mass, including its paint. Repeated faces and faces that shrink to a line disappear. A small
shell inside one cell goes whole. The renderer uses the cell diagonal to choose a level and
fades between levels as usual. The pixel tolerance and shadow choice for these copies are
in docs/RENDERING.md under `ModelScatter`.

- **How a level is made** (`assets/mesh_simplify.zig`): edges are folded together, the one that
  changes the surface least first, measured against the full mesh by the planes it was made of. A
  level names the full mesh's own vertices, so it costs an index list and nothing else, and skins,
  morph targets and colours move as they did. Seams, the borders of a texture's layout (the
  second one too), hard edges and open edges stay where they are, a small separate part (a fence post, a bolt) either keeps
  its shape or goes whole, and the reduction stops where the next step would show up close.
- **What it knows is an error in metres**: how far the level strays from the full mesh. The
  renderer multiplies that by the entity's scale and the pixels a metre covers at that distance
  (`gpu/detail_choice.zig`), takes the coarsest level under one pixel, and changes back a little
  later than it changed there, so standing on the line does not flicker.
- **A change is a cross-fade** over 16 frames: one level gives up pixels of the same 4x4 pattern
  the other takes, so nothing pops and there is never a hole. A camera that jumps just changes. The
  shadow is the level's that the picture shows.
- **Where it is on**: `zigame run`, a packaged game, the editor's preview and `bench`. A
  screenshot, a thumbnail, a golden or a render test draws the full mesh, so none depends on the
  frames before it.
- **Off** for one file with `"detail_levels": false` in its import settings, or for one entity
  with `MeshRenderer.detail_levels`. A `Lod` beside the `MeshRenderer` (docs/RENDERING.md →
  "Level of detail") always wins: the full mesh and its hand-made levels are drawn as they are.
- **Only the picture.** Physics, picking, the importer and the bounds read the full mesh, and the
  levels come from the renderer's own copy, so no digest moves.
- **What stays whole**: a mesh under 300 triangles; one its file says is see-through, in any of
  its variants; a model made
  of separate boxes or cards (a house of planks, a crown of leaf cards: nothing can fold without a
  hole, so it comes down little or not at all); the engine's own shapes, terrain, chunks, cloth,
  crowds and mesh particles, which have their own ways.

Making them takes about 2.5 ms for a thousand triangles, on the loader's thread, once
("Kept between runs"). Measured on the dense scene at 1080p on a Radeon 8060S, against the arranged
meshes above drawn whole. The GPU's times are against the file's own order, each the best of five or
more runs taken in turns, on a GPU other programs were using:

| | dense, from a street | dense, from a hill | Lamplighter |
| --- | --- | --- | --- |
| triangles drawn | 12.7 M → 7.8 M | 18.6 M → 10.1 M | 0.15 M → 0.14 M |
| vertices shaded, `main` | 9.83 M → 6.40 M | 14.19 M → 8.23 M | 0.129 M → 0.12 M |
| vertices shaded, shadows | 10.64 M → 7.11 M | 14.99 M → 8.94 M | 0.607 M → 0.55 M |
| `main` | 5.5 → 2.5 ms | 8.5 → 5.1 ms | no difference |
| the frame | 9.6 → 5.3 ms | 13.2 → 9.1 ms | no difference |
| meshes on the GPU | 10.4 → 12.3 MB | the same | 1.7 → 2.3 MB |

Draw calls go from 65 to 119 there: entities that shared one draw now show different levels. At
1280x720 the view from the street differs from the full one by more than 24 of 255 in 282 of 921,600
pixels, the one from the hill in 5,174 (the edges of far crowns).

### Compressed textures

A picture a material wears sits on the graphics card as 4x4 blocks the card samples directly: a
quarter of the memory or less, and less to read for each pixel. Nobody asks for it.

- **The format is the map's** (`assets/texture_cook.zig`): BC7 for base colour, emission and
  metallic-roughness, BC5 for a tangent-space normal map, BC7 for one that is a detail
  ([RENDERING.md](RENDERING.md) → "Close and far": its blue says how uneven each texel is, made with
  its levels), BC4 for an occlusion map of its own and
  for a surface's heights ([RENDERING.md](RENDERING.md) → "Depth in a surface"), which are one number
  a texel and take an eighth. BC5 keeps x and y; the shader rebuilds z
  (`texel_normal` in `scene_uniforms.wgsl`), so every level is of length 1. Named in the same file as
  the roughness, the occlusion is that picture's red and costs nothing.
- **Not used**: BC1, which takes half of BC7 and changes a colour at least three times as much (1.4 to
  6.5 of 255, root mean square, in 40 pictures, against 0 to 1.2); BC2 and BC3, as large as BC7 and
  worse; ASTC, since every desktop card has the BC formats and a browser loads whole.
- **A surface layer's maps** (a clear coat, sheen, glass) share one texture array, which has one
  format, so an array goes into BC7 whole or stays as it is. The coat's normal map is in it with
  its z, held to a normal map's limits.
- **The encoder is ours** (`image/block_encode.zig`): Zig, no library. A 1024 texture with its
  mip chain takes about 0.1 seconds, a noisy photograph of that size a second.
- **A picture that would look worse stays as it is.** The blocks are measured against the
  original: 3 of 255 on average for colours and packed numbers, 2 for normals and an occlusion, with
  hardly a block (one in 500) far off. An occlusion too fine for BC4 goes into BC7. All of 127
  pictures from the example games, the dense scene, a
  character and a photographed leather passed: 0.4 on average and 1.67 at most. The worst corner of
  the worst ones, enlarged six times, could not be told from the original.
- **Never touched**: sprites, tile maps, particles, unlit decals, screens, fonts, the sky, light
  ramps, lookup tables, a file with `"filter": "nearest"`, one under 128x128 pixels, and one whose
  sides are not multiples of 4 (the card has no such blocks).
- **Off** for one file with `"compress": false` in its import settings.
- **Where it is on**: `zigame run`, a packaged game, the editor's preview and `bench`, on a
  graphics card that has the formats (every desktop one). Screenshots, thumbnails, goldens and
  render tests sample the file's own texels, and so do the browser build and a card without the
  formats. A Debug build uses what was made and makes none. A screenshot of a scene whose pictures
  take more than their budget that way compresses them after all, once ("Streamed textures").

A picture nobody compressed yet is drawn as it is. Up to four threads beside the game make the
blocks, those of what is blurred on the screen first, and the texture is swapped when they are
there, so nothing waits (`assets/cooker.zig`). A picture that keeps its texels has its levels kept
as they are, for "Streamed textures" below.
`bench` makes them before its first frame. The dense scene's textures go from 413.8 to 103.5 MB and
Lamplighter's from 38.4 to 9.6 MB. A frame takes as long as before on a Radeon 8060S at 1080p: the
gain is room.

**A packaged game carries them ready-made** (`package/cook_assets.zig`): `zigame build`,
`zigame publish` and `/publish` compress what the copied files name as a map (the scenes,
prefabs, materials and scripts) and what is inside their models, so a player's machine never does.
Once any of them names a `SurfaceWear`, that is also the heights of every normal map that has none
beside it, for dirt lies in their hollows ([RENDERING.md](RENDERING.md) → "Wear").
The original picture stays beside the blocks, for a card without them, so **the download grows**,
and the build prints by how much: with the detail levels 10 MB on Lamplighter's 35 (5 on 33 once
zipped), and on the dense scene, which is nearly all textures, 100 MB on 67 (54 on 62 zipped). A
map whose name a script puts together from parts is not found and is drawn as it is. The browser
build carries none and stays the size it was.

### Streamed textures

A game may have more textures than the graphics card has room for, so those of its materials are kept
within 2 GB, or what `project.json` says: `"rendering": {"textures": {"budget_mb": 4096}}`
(**Settings → Rendering**, `zigame rendering <dir> set '{"textures": {"budget_mb": 4096}}'`, the tool
`set_rendering_settings`, and `/set_rendering_settings` in the editor's chat). While all of them
fit, each is whole, as it always was. Past that a material's textures hold the mip levels the picture
shows, and larger ones come as something gets near:

- **What a draw needs** (`assets/texture_need.zig`): from how far ahead the nearest part of the mesh
  is that the picture can show, and how closely the mesh packs its pictures, which is measured when
  it is loaded (`assets/uv_density.zig`). No pixel reads a larger level than that, so the picture is
  the one with every level in memory, byte for byte. What is behind the camera needs what it would
  if the camera turned. A mesh that stands still says it every thirteenth frame
  (`gpu/world_textures.zig`), and at once when it comes into the picture, when it moves or gets other
  textures, when the camera is about to pass it, zooms or is suddenly somewhere else, and for a picture
  that is read back. A scene drawn smaller than its window asks for what the whole one shows, and one
  rebuilt from several frames for a level more, since that is what it reads
  (docs/RENDERING.md → "Render scale").
  The shadow of a picture with holes in it (a fence, leaves) is no reason for a level: past the budget
  it is thrown by the level the picture shows, where a shadow map may be finer than that. Nor is a turn
  on the spot: from the middle of the picture to its corner a thing grows by up to a level, and says so
  within those thirteen frames.
- **What there is room for** (`assets/texture_plan.zig`): when even that is too much, levels go one
  at a time, first where a pixel of the screen loses least for the memory it frees, so what is behind
  the camera goes before what is in front of it. When there is room left, what the picture shows gets
  the next larger level before it asks for it, the one it will ask for soonest first, and what is
  loaded stays in the rest. A level the picture no longer asks for still counts for 16 frames, and for
  128 while it asks for hardly less, so nothing comes and goes with an eye that sways.
- **How it gets there** (`gpu/texture_stream.zig`): a texture starts with its levels of up to 128
  pixels. Two threads read the larger ones, each frame uploads what fits in two milliseconds, and a
  level is drawn once all of it is there. A blurred texture gets its 1024 level before any other gets
  its last one.
- **A picture nobody compressed yet**, or whose levels could not be kept (a folder that may not be
  written to, a full disk), is in no file to read levels from. It comes whole, gives levels
  back when there is no room for them, and is loaded again when it needs them; a model's own
  pictures share half of what room is left until they are compressed.
- **A kept file that is spoiled** (each level is held to a checksum) is thrown away and made again. A
  packaged game writes nothing into its own folder: it reads the picture itself instead.
- **A picture that is read back waits**: a screenshot, a thumbnail or a replay's frame has every
  level it shows before it is drawn, however slow the disk is. The window goes on with what its own
  draws asked for: a few pictures from another camera make it forget nothing. When the graphics card is
  gone or has no memory for a level, the picture fails with that error; a window draws what it has and
  tries again, later each time.
- **A 3D model on a screen** (docs/UI.md → "A 3D model on a screen") asks as the scene does, within the
  same budget. Over a window no frame waits for it: it is drawn with the levels there are, and again
  until it has all that it shows.
- **Whole always**: what a mesh does not say how near it is to (a sprite, a particle, an unlit decal,
  a screen, a custom shader's textures), a toon ramp, and everything in a browser, which has no threads to read
  with, or on a card without the block formats. A picture with no kept levels is whole too (`"filter": "nearest"`,
  under 128x128 pixels).
  `"streaming": false` beside the budget holds every texture whole, whatever that takes.
- **What never gives way** can be more than a small budget by itself: the textures that are whole always,
  and of each other one its levels of up to 128 pixels. 96 textures took 2.1 MB of a budget of 1.
- **How it stands** is `textures` in `get_perf` and in `bench`'s JSON (docs/TESTING.md → "The perf
  monitor"): what they take, what the picture asks for and what is short of it. File by file it is in
  `zigame perf --memory` and on the performance panel's **Memory** page: how much of each texture is
  there, and why no more is. Where that shows, the view `textures` colours blue (docs/RENDERING.md →
  "Views of what a picture costs").

A street of 96 materials with four maps of 4096x4096 each, drawn at 1920x1080 on a Radeon 8060S, its
files not read before:

| | `"budget_mb": 1536` | `"streaming": false` |
| --- | --- | --- |
| every surface has its picture | after 0.4 s | after 11 s, 10 of them in one frame |
| every pixel is sharp | after 1.6 s | after 11 s |
| the textures take | 0.4 GB, and 1.4 GB at most on a run down the street | 7 GB |
| the whole game takes of graphics memory | 0.6 GB, and about 2 GB on that run | 15 GB while it loads, then 7.6 GB |

On that run, 34 s at 8 m a second, no texture was ever half a level short of what the picture asked
for. After a jump to a place not seen before, with 300 to 650 MB to bring, everything was sharp in 0.9 s
on average and 1.4 s at most. Asking takes the processor about a millisecond a frame for 10,000 meshes
that all move, far less for those that stand still, and nothing while every texture is whole.

It is about the picture alone: no tick, script or digest can tell what is loaded.

### Pictures that cost more than they show

`zigame check` (and the `check` tool) looks at every picture the scenes and prefabs wear and names
the ones that take memory for nothing or are read as what they are not
(`project/texture_check.zig`). Each is a warning that says who wears it and what to do:

- **Too large for where it is used**: it has more than 4096 texels to a metre on the thing that shows
  it the largest, in any scene. What is half a metre from a 4K screen's camera shows 3741 of them, so
  a 4096 map on a box 20 cm wide has thirty for each one that is seen. It names the size that looks the
  same, and what that saves (nothing is said below 4 MB). How large a thing shows a picture comes from
  its mesh's UVs, its size in the scene, and the material's `uv_scale`, `detail_scale` and `mapping`.
- **Not compressed for its sides**: a graphics card keeps blocks of 4x4 texels, so a picture of
  1023x1023 takes four times what one of 1024x1024 does.
- **Without its smaller sizes**: `"mipmaps": false` on what a mesh wears flickers from afar, and all of
  it stays in memory however far it is.
- **In the wrong colour space**: an import setting `"color_space"` that contradicts how a material
  reads the picture, and a normal map that was saved as colours (its red and green are 188 on average
  where they should be 128, so the whole surface leans).
- **Not there, or not readable**: a map a material names that no file is, or one no loader takes.

A picture is judged once, by all that wear it: a texture on a tiny coin and on a wall is judged by the
wall. What a script, a screen, a package or `project.json` names may be shown at any size, and so may
what lies on terrain, cloth, a sprite or a particle: of those none is called too large. Of a file only
its first bytes are read, whatever size it says it has. Twelve of each kind are named, and the rest are
counted.

### Kept between runs

What takes time to make is written to `.zigame/cooked/` and read from there afterwards
(`assets/cooked.zig`). A file is named after a hash of what it was made from, so it is never out of
date: another model is another name. A texture's file has its levels one after the other, the
smallest first, each with a checksum (`assets/level_file.zig`), so one is read without the rest; one
that is spoiled is made again. A second small file says which one a picture became, so a picture that
did not change is not even read. The folder is git-ignored with the rest of `.zigame/` and may be
deleted at any time. Past 2 GB it loses what nobody read for a month, oldest first, and past 32 GB
the oldest of the rest. The project's own files are never changed. A packaged game has its own, made
when it was built, and never writes there.

## Materials as files

`assets/materials/<name>.json` **is** the `Material` component — the same keys,
the same JSON conventions, the same JSON Schema (`zigame schema <dir>
Material`), the same validation, because the parser hands the bytes to the scene
loader's own field walker with the `Material` metadata. There is no second
format and no second parser, so a field added to the component is in material
files the same day.

```json
{
  "base_color": [0.44, 0.28, 0.16, 1],
  "roughness": 0.85
}
```

An entity wears one by naming it where a colour would go:

```json
"MeshRenderer": { "mesh": "cube", "material": "assets/materials/wood.json" }
```

- An **inline `Material` component** on the same entity **wins** — it is the
  more specific authoring, and it is what a one-off tweak in the inspector
  writes.
- The file is cached and **hot-reloaded**: edit it and the picture changes on
  the next frame.
- A file that does not parse is one logged line and the mesh still draws.
- `zigame check` validates every material file a scene names.

The `sandbox3d` template ships five to start from: `metal`, `plastic`, `wood`,
`glass`, `emissive`.

## Fonts

`project.json` carries the project's fonts:

```json
{ "fonts": { "Pixel": "assets/fonts/Pixel.ttf" } }
```

Importing a `.ttf`/`.otf` adds the entry (named after the file) and copies the
file; nothing is spawned. A `Label` then names it:

```json
"Label": { "text": "Score 128", "font": "Pixel" }
```

`sans` and `mono` always mean the engine's own faces and may not be redefined;
an empty name is `sans`. A name the project does not have draws in the fallback
face rather than leaving the HUD blank, and `zigame check` warns about it.

The fonts are read when the project opens and held for the process
(`src/project/fonts.zig`), because a HUD overlay is handed a `World` and a
render target, never a project — the editor builds one inside its preview pane,
`zigame run` builds another and a headless screenshot a third. Each overlay
registers whatever it has not seen yet at draw time. The bytes are never freed,
and the same file is held once: dvui keeps the byte *pointer* and reads it for
every new text size, so handing that memory back is one font silently becoming
another, or a crash. A second session opened beside the one on screen (the
editor's copy of a lane's world, the replay runner) only adds the fonts that are
missing (`Session.OpenOptions.fonts = .add`).

A font that arrives while the project is open is drawn on the next frame, with no
restart: from an import, a merged lane, a name added to `project.json`, a file that lands
after its name did (a `git pull`), or a new cut saved over the old one
(`fonts.refreshProject`, `fonts.refreshFile`). ⚠ dvui remembers the fallback it drew for a
name it did not know for as long as a label on screen uses that name, so an overlay that
gains a face forgets every face it had resolved (`HudOverlay.syncProjectFonts`).

### Bundled fonts

zigame carries ten display faces, so a game's title can have a look without a
download. Each is the unmodified file from the
[google/fonts](https://github.com/google/fonts) repository under the SIL Open
Font License 1.1; THIRD_PARTY_NOTICES.md has each one's copyright line, version,
designer and source, pinned to one commit (`assets/fonts/bundled.zig`).

| Name | Look | Size |
|---|---|---|
| `Monoton` | neon tubes, capitals only: lit signs, synthwave and arcade titles | 52 KB |
| `Press Start 2P` | 8-bit arcade pixels | 118 KB |
| `Bungee` | heavy block capitals: street signs, loud headlines | 119 KB |
| `Bebas Neue` | tall condensed capitals: sports, action, clean HUDs | 61 KB |
| `Lilita One` | chunky and rounded: casual and kids' games | 28 KB |
| `Orbitron` | squared and geometric: sci-fi, space, racing | 39 KB |
| `Patrick Hand` | neat handwriting: notes, cozy and paper games | 215 KB |
| `Cinzel` | Roman inscription capitals: fantasy, myth, RPG | 125 KB |
| `Creepster` | dripping horror lettering | 63 KB |
| `Black Ops One` | military stencil: shooters, tactics | 167 KB |

A theme or a style names one by its exact name, and the project gets a copy:

```json
"theme": { "styles": { "neon": { "font": "Monoton", "glow": 24, "glow_color": "#ff3df5" } } }
```

`set_theme` (and `zigame theme <dir> set`) copies every bundled face the theme
and its styles name before it writes the theme, and a hand edit of the theme
does the same when the editor reloads it (an engine write, so the watcher does
not read it back). The copy is plain files:

- `assets/fonts/<Folder>/<file>.ttf`, byte for byte zigame's, and `OFL.txt`
  beside it (the licence must travel with every copy);
- a `fonts` entry in `project.json`;
- a folder record in `credits.json` (the designer, the source and `OFL-1.1`),
  so CREDITS.md and a `Credits` screen name it.

A Text or a Label that names one itself, with no theme behind it, brings it in
through `set_theme {"fonts": ["Creepster"]}` or `zigame theme <dir> fonts add
Creepster`. `zigame theme <dir> fonts` (`list_fonts`, `/list_fonts`) lists every
face a game can name: sans, mono, the project's own and the bundled ones with
their looks. Opening a project never writes: a bundled name nothing copied
stays a name, drawn in sans, and `zigame check` warns with the command that
brings it in (a near miss such as `press start 2p` gets the right spelling).

What is refused: a name zigame does not bundle (`fonts` lists them), `sans` or
`mono`, and a file already at the copy's path that is not zigame's (it is never
overwritten). A project's own font of the same name wins: nothing is copied
over it. Five of the faces carry a Reserved Font Name (Monoton, Creepster,
Orbitron, Press Start 2P, Lilita), which binds only modified versions, so a
copy stays unmodified; a test holds each file to its SHA-256.

**Why embedded.** The bytes are part of the executable (986 KB of TTF; the
ReleaseFast editor is about 195 MB), not a `fonts/` folder beside it: the updater
replaces only the executable, a cross-packaged runtime is one file, and a test has
no install folder to find. The cost: a packaged game is that executable, so it
carries all ten, while the files it ships as data are only the copies its project
holds. The browser build embeds none (`bundled_fonts.carried`); a project carries
its copy, so a web export has it like any other file.

## Where-used

`zigame asset <dir> ls` reports, per file, its kind, its size, whether it has a
sidecar, **how often the project names it**, and the first place that does
(`scenes/main.json:12`). A folder whose name begins with a dot is left out (the
`.git` of a repository inside `assets/`). One scan (`src/assets/usage.zig`) answers for that list and its
`/assets` → Delete unused, for `zigame asset rm`, and for the agent's `remove_file`, which takes
files of any kind (docs/PROJECT_FORMAT.md → "Removing a file"). It is generic: it parses the
JSON of the scenes, prefabs, screens, time lines, conversations, snapshots and packages, of the game's own
tables in `data/`, of its lines in every language (`strings.json`, `strings.de.json`)
and of `assets/` itself (materials, state graphs, movesets), plus
`project.json`, and compares every string value, so it finds `MeshRenderer.mesh`,
`MeshRenderer.material`, the four `Material` texture slots, `Sprite.texture`,
`Tilemap.tileset`, `Tilemap.map`, `AudioSource.clip`, a theme's font, a time line's sounds, the
voice of a line and any component added after it was written — with no list of field names to keep in step.
The Lua of every folder, the native code in `src/` and the Python tools in `tools/` and `art/` are
scanned as text: a script that mentions the path in a string counts as a user, which is what keeps
`zigame asset rm` from deleting a sound the game plays (quotes in a comment count too, and
`@import("enemy.zig")` is the file beside). A file's whole name counts whatever a line puts beside
it: `"loading " .. "assets/hop1.wav"`, a list of files joined with `";"`, an argument of
`string.format`, a rich text's `<img src=assets/key.png>` or `[icon=ui/coin.png]`, also one that
`gsub` puts into it; and in
Lua's `[[…]]` as in quotes.

**A name put together fits every file it can be** (`assets/built_names.zig`):
`"assets/hop" .. n .. ".wav"` fits `assets/hop1.wav` and `assets/hop2.wav`, a table's
`hop{n}` beside a script that adds the folder does too, and `path:gsub("%.png$", "_n.png")`
fits every file with `_n.png` in its name. Such a file is told as **"may be used"**, with the
line that says so: a single `"assets/" .. file` fits every asset there is.
What a function or a choice gives can be anything: `table.concat(parts, "/") .. ".png"` and
`(big and "boss" or "slime") .. ".png"` fit every picture. Where the rest says no file, the text
written there does: `(self.folder or "assets/foes") .. "/" .. name` fits all that is in `assets/foes`.
A name whose ending another line puts on, `local path = folder .. "/idle"`, fits every file that goes
on from there.
A text that a path is compared with or searched for, `path:sub(1, 7) == "assets/"` or
`path:find("assets/")`, has no file in mind, and counts only when it is a whole name.

**A name the engine completes is a file too** (`assets/completed_names.zig`): a row `win` of a
`Screens` is `ui/win.json`, `zigame.require("util")` is `scripts/util.lua`, a play test's
`t.load_snapshot("boss")` is `snapshots/boss.json`. A script that hands `zigame.require` a variable
may mean any text it has in it.

**The scenes that are open count as they are now**, a picture that was put on a minute ago and
saved nowhere among them. What their files say counts beside them for the list and for `asset rm`,
where a file no checkpoint has would be lost; `remove_file` keeps a copy first, and goes by the open
scene alone.

**What none of these names is looked for in every other text of the project**
(`project/mentions.zig`): the keys of a table, `data/*.csv`, a list in a text file, a name in
other capitals (the same file, on a disk that ignores them). A file whose whole name stands
there may be used too, unless another folder is written before it. So may all that is left
when a file or folder of the project cannot be read. A licence or a README is kept as long as a
file is there that it can be about, in its folder or below, and a `.blend` in `assets/` always: no
model says which one it was made from. (`remove_file` takes that one, for Undo brings it back.)

**A model's own files count too**: every `.gltf` and `.glb`
under `assets/` is read for the buffers and images it names (a GLB's JSON chunk
alone, never its binary), each through `gltf.externalPath`, and each counts one
user per model naming it — a Kenney kit's `Textures/colormap.png` is named by every
GLB of the kit and by no scene, and `/assets` → Delete unused used to offer it. A
`.blend` in `art/` uses the model it is exported to, which its next save would bring back;
and an asset uses its own import settings and its recipe, a character its body, its kept poses and
the clips it borrows.

**So does a model another one borrows clips from** (docs/RENDERING.md → "Clips from another model").

A count of 0 is an unused asset. `zigame asset <dir> rm <path>` deletes it (and
its sidecar, and a model's `.poses.json`, `.clips.json` and `.body.json`; a body that another
character falls with stays). One that is used, or may be, it refuses, says where, and tells you to pass
`--force`. `/assets` → Delete unused takes those with a count of 0 alone, and `remove_file`
names every user. Nobody sees a name that `gsub` makes of a text on another line, one written with
escapes (`"assets\47fox.png"`), a module whose name comes from another file, or, on a disk that takes
the two for one file, another case of a letter outside ASCII (`ÉTÉ.png` for `été.png`) and its other
Unicode form.
The scan reports running out of memory instead of skipping the file
it could not read into memory: a short count is a used file called unused
(`src/assets/out_of_memory_tests.zig` fails every allocation of the scan, the
importer's dedupe walk and a glTF's parse one at a time; the renderer's cache,
which answers "not loaded" rather than an error by design, has the same sweep in
`cache_tests.zig` and must give back every byte).

## The engine reads

| Kind | Formats | Notes |
| --- | --- | --- |
| Texture | PNG, JPEG | `image/png.zig` (8-bit grey, RGB or RGBA, not interlaced) and `image/jpeg.zig`, both dependency-free; see "JPEG" below. The file's first bytes decide which, whatever its extension says (`image/picture.zig`). A PNG with a second header, or a JPEG with a second frame, is refused: it would be of two sizes. |
| Model | glTF 2.0 `.gltf` + `.glb` | the subset in docs/PROJECT_FORMAT.md → "Assets"; images inside a glTF are PNG or JPEG; extensions: "glTF extensions" below. **Sparse accessors are read** (`assets/gltf.zig`, `Loader.sparse`), over a buffer view or over zeros — what Blender writes for shape keys by default (`export_try_sparse_sk`) — wherever an accessor is: positions, normals, UVs, colours, joints, weights, indices, morph deltas, inverse binds, keyframes. Each count, offset and index is checked first; an index past the accessor, or out of the spec's increasing order, refuses the file by name (`accessors[41].sparse.indices[3] is 900, past the accessor's 812 elements`) |
| Sound | WAV, OGG Vorbis | docs/AUDIO.md ("Formats"); FLAC and MP3 are compiled out |
| Font | TTF, OTF, TTC | through dvui's FreeType |
| Sky | Radiance `.hdr` (RGBE: flat, old and new RLE, `-Y`/`+Y` rows) | `image/hdr.zig`, dependency-free and bounded; decoded to at most 2048 texels wide for the background, 256 for the lighting (docs/RENDERING.md → "Environment"). No `.exr`. |

### JPEG

A JPEG works wherever a PNG does: an import or a drop, a kit, a fetched file, a
material slot or material file, a sprite, a tile sheet, a decal, a UI image, and
inside a glTF (embedded, in a buffer, or a file beside the model). It gets the same
mip chain, colour space and sidecar, and it travels in the packaged game as the file
it is.

- **What is read**: baseline, extended and progressive Huffman JPEGs at 8 bits,
  grey, YCbCr or RGB, at any chroma subsampling, with or without restart markers. The
  pixels are libjpeg-turbo's, byte for byte (`image/jpeg_tests.zig` and its
  reference pictures).
- **What is refused, in words**: CMYK, 12-bit, arithmetic-coded, lossless and
  hierarchical files, and a file cut short.
- **No transparency**: a sprite sheet or a UI picture with an alpha channel stays a
  PNG, and sheet detection (which reads transparent gutters) never fires on a JPEG.
- **Normal and metallic-roughness maps load from a JPEG too**, but its compression
  bends those numbers; keep them PNG where you have the choice.
- **A photo's EXIF turn is not applied** (glTF asks for the pixels as stored). The
  import warns when a photo asks for one.

### glTF extensions

| Extension | What the engine does |
| --- | --- |
| `KHR_texture_transform` | read: each map's `offset`, `rotation` and `scale` (and its `texCoord`) are worked into the UVs at load ("glTF materials" below) |
| `KHR_mesh_quantization` | read: byte and short positions, normals, tangents and UVs, normalized or not |
| `KHR_materials_unlit` | read: the base colour and its texture, with no light or shadow on it. A `Material` component still wins; one with `keep_base` keeps the file's `unlit` |
| `KHR_materials_emissive_strength` | read (docs/RENDERING.md → "Materials") |
| `KHR_materials_clearcoat`, `KHR_materials_sheen`, `KHR_materials_ior`, `KHR_materials_specular`, `KHR_materials_anisotropy`, `KHR_materials_iridescence`, `KHR_materials_transmission`, `KHR_materials_volume`, `KHR_materials_diffuse_transmission` | read, numbers and maps (docs/RENDERING.md → "Surface layers") |
| `KHR_materials_variants` | read ("Variants", below) |
| `KHR_draco_mesh_compression`, `EXT_meshopt_compression`, `KHR_meshopt_compression`, `KHR_texture_basisu`, `EXT_texture_webp` | not read as they are: a file that requires one is refused with the extension's name, and a texture with no plain copy beside it is untextured, with a warning |
| anything else | a file that **requires** it is refused by name; one that only **uses** it loads, and the import names what was left out |

`gltf.read_extensions` and `gltf.converted_extensions` are the two lists, and
`Loader.checkExtensions` is the one check. Before it, a file that required an extension
the engine does not read loaded wrong with nothing said.

**What was left out is said** (`Model.notes`): extensions, an image that is neither PNG nor
JPEG, and a map whose layout a mesh has no room for ("glTF materials" below). `import_asset` returns each line as a
warning, a kit says each line once however many of its models ask for it
(`a.glb and 2 more: …`), and a model loading into the picture logs it.

### glTF materials

A model is drawn with all five maps its file gives it, each in its own colour space: base
colour and emissive (sRGB), metallic-roughness, normal and **occlusion** (numbers). What the
renderer does with them, and what a `Material` component over the model keeps, is
docs/RENDERING.md → "Materials". `normalTexture.scale` is kept to -8..8 and
`occlusionTexture.strength` to 0..1; a map a file has but does not show (an emissive picture
under a black `emissiveFactor`) is never decoded.

The maps of a surface's **layers** (a clear coat's, a sheen's…) load the same way, for the
layers the material's numbers turn on. A material's are kept in two arrays, one of colours and
one of numbers, so a picture used twice is there once and smaller ones are scaled up to the
largest (`layer_maps.zig`).

**Two UV layouts a mesh.** A map's layout is its UV set (`texCoord`) with its
`KHR_texture_transform` applied. The base colour's is the mesh's first; the first other one a
map asks for (usually baked shading on `TEXCOORD_1`) is its second, held beside the vertices
and only in meshes that have one, 16 bytes a vertex. A map laid out in a third way is read by
the nearest of the two and the import says so (`gltf_material.Plan`,
`gltf_extensions_tests.zig`). A `Material`'s `uv_scale` and `uv_offset` move the first
layout and leave the second, which is the model's own.

### Variants

A file may offer its model in several looks (`KHR_materials_variants`: a shoe in three
colours), each giving some of the parts another material. **`MeshRenderer.variant`** names the
one to wear, whatever its case; empty is the file's own look, and so is a part no variant names.
Every look's pictures load with the model, so a change, from a script too, shows on the next
frame. A `Material` beside the model goes over the look it wears.

`zigame asset <dir> render <file>` (`render_asset`) lists the names, and `zigame check` warns of
one the file, or a `Lod`'s further mesh, does not have. A file's first 64 are kept. A `Crowd`
draws the file's own look.

### A skinned model at rest

A file may keep a skinned mesh's vertices in units of their own and undo them somewhere only
an animation looks: gltfpack puts a quantized rig's scale in the inverse bind matrices, and a
centimetre rig often sits under an armature node scaled by 0.01. An `Animator` applies those
matrices; a model with none draws its vertices as they are, and so do its bounds, its
colliders and its crowd bake. A 4 m rig from gltfpack measured 16383 units, was taken for
millimetres and scaled by 0.001, and then drew 4 mm tall once it was animated.

So the loader carries the vertices to where the skin rests (`Loader.restSkins`): through the
matrix its heaviest joint puts them through, whose inverse goes into the inverse bind
matrices. An animated picture does not change, and the model stands at its real size, the
right way up, before anything animates it. Vertices already there, as every example's are,
stay as they were to the bit. A matrix with no inverse, one that mirrors, or one that is not
numbers is left alone. `scale` and `up_axis` come after, once, as for any model.

## Files

| File | What |
| --- | --- |
| `src/assets/import.zig` | kind, content validation, dedupe, the name that does not overwrite, the units ladder, a model measured as it loads |
| `src/assets/import_kit.zig` | a kit in one call: sources to groups, what is taken, a model's own files, the layout, dedupe, the `_2` folder, sidecar scales and grids, a kit's licence file |
| `src/assets/zip_reader.zig` | a ZIP read from memory, every name, size, offset and CRC checked (fuzz target `zip`) |
| `src/assets/credits.zig` | `credits.json` and `CREDITS.md`: the licence table, records by file or folder, `check`'s rules, reading a kit's licence file (fuzz target `credits`) |
| `src/ops/asset_ops.zig` | `import_assets`, `fetch_asset` (the fetcher seam, `Session.asset_host`), `credit_asset` |
| `src/assets/import_settings.zig` | the sidecar: parse, validate, encode-only-what-differs, the JSON Schema, sheet detection |
| `src/sound_design/recipe.zig` | a made file's `<file>.recipe.json`: parse, write, the partial `params` readers |
| `src/ops/sound_design_ops.zig` | `make_sound`, `make_music`: the file, its recipe, a track's loop point, the credit, one checkpoint; a preview played |
| `src/assets/gltf.zig` | `Model.applyImport` (scale, up axis, merge), `Model.bounds`, `placePoint` |
| `src/assets/gltf_material.zig` | a material's maps, and how a mesh's two UV layouts serve them |
| `src/assets/material_file.zig` | `assets/materials/*.json` ⇄ the `Material` component |
| `src/assets/usage.zig` | the where-used index |
| `src/assets/built_names.zig` | the names a line of code or a table puts together, as patterns |
| `src/assets/completed_names.zig` | the names the engine completes: a screen's, a module's, a snapshot's |
| `src/assets/cache.zig` | the GPU-side cache: textures (per colour space), meshes, tilemaps, materials, sidecars; synchronous or background loading, `pump`, the placeholders' `isPending` |
| `src/assets/decode.zig` | every CPU step of a load (read through a `Reader`, decode, mip chain, parse) — run inline or on a loader thread |
| `src/assets/mesh_prepare.zig`, `mesh_order.zig` | a loaded model's triangles and vertices in the order the GPU draws fastest |
| `src/assets/mesh_simplify.zig`, `mesh_levels.zig` | a mesh's detail levels: the folding, and what a model's mesh hands it |
| `src/assets/cooked.zig` | what was made of the project's files, kept in `.zigame/cooked/` |
| `src/assets/texture_cook.zig` | which pictures become blocks, how good they must be |
| `src/assets/cooker.zig` | the thread that makes them beside the game |
| `src/image/block_encode.zig` | the BC7, BC5 and BC4 encoder |
| `src/package/cook_assets.zig` | detail levels and blocks made for a packaged game |
| `src/assets/loader.zig` | the background loader: one to four worker threads, `submit` / `takeDone` / `claim` / `cancel` |
| `src/assets/mip_chain.zig` | the CPU mip chain, averaged in linear light, and the halving of a picture longer than a texture may be; the sRGB curve is a table filled once from the formula, and gives the formula's bytes |
| `src/assets/texture.zig` | GPU textures, uploaded from a chain |
| `src/project/fonts.zig` | the project's fonts, held for the process |
| `src/ops/asset_ops.zig` | `importAsset`, `listAssets`, `removeAsset` |
| `src/ops/gate9_tests.zig` | importing through the ops, end to end |
| `src/editor/asset_drop.zig` | what a dropped file will do, and the sentence that says so |
| `src/editor/import_card.zig` | which asset an entity shows, and the sidecar's rows |
| `src/editor/assets_sheet.zig` | the `/assets` sheet |
| `src/editor/asset_thumbs.zig` | thumbnails, derived once into `.zigame/thumbs/` |
| `src/editor/gate9_tests.zig` | the same gate through the drop gesture and the panes |

## The editor's half

Three surfaces, all of them built on the ops above and none of them holding any
asset logic of their own.

### Dropping a file on the picture

A drag over the preview lights the picture's own hairline **accent** (or
`destructive`, for a file the engine cannot read) and puts a `ds.pill` at the
bottom of the free area saying what will happen: *Drop to add a picture here*,
*…a sprite* (a 2-D scene), *…a model on the surface*, *Drop to texture Cube*,
*Drop to add a sound on Cube*, *…a font*, *Drop to make this the sky* (a `.hdr`). The sentence is
`editor/asset_drop.hintFor`, which is pure and tested; the pill and the frame
are `PreviewPane.drawDropPill` / `drawDropOutline`.

On release, **one `import_asset` per file**:

| What is under the pointer | `place` | `target` |
| --- | --- | --- |
| empty space, or a ground plane | the world point under it | — |
| an entity, for a **texture** or a **sound** | — | that entity |
| an entity, for a **model**, a **font** or a **sky** | the world point under it | — |

"The world point under it" is the first surface a camera ray ENTERS
(`inspect_drawer.rayHit`, the shape tests `End` already used), then the ground
plane — `y = 0` in 3-D, `z = 0` under an orthographic camera, which is where a
2-D scene's sprites live — then the point the editor camera is looking at. So a
model dropped on a table stands on the table.

A **model** never attaches: dropping a tree onto a crate means "put the tree
here", not "turn the crate into a tree". A **texture** and a **sound** do,
because both are things an entity HAS.

Each import makes its own checkpoint (the op does), so two files dropped at once
are two undos; the editor only records the caption for the status strip and the
agent's context ring, the way it does for an undo. `deduplicated` becomes
"already in the project" and the first warning — the unit ladder's, a detected
sheet's — wins the strip, because that is the line a person needs.

**The gesture reaches the editor through one function**,
`PreviewPane.dropFiles(paths, point)`, fed live by the SDL backend and called
with synthetic paths by the gate test. SDL spreads one drop over four event
kinds and dvui has no event for any of them, so the design system's platform
backend collects them (`ds.drop`, dvui-ds `88b89b1`) and `src/game.zig` hands
the result over once a frame.

⚠ **A hovering drag does not carry the file names on every platform.** Windows'
`IDropTarget::DragOver` gives a point and nothing else; the names arrive with
the drop itself. So the pill shows the invitation ("Drop a picture, model, sound,
font or sky") until the drop on Windows, and the specific sentence wherever the
platform is more forthcoming — both out of the same function, so they cannot
drift.

### Import settings in the drawer

Select an entity that shows a file — a `MeshRenderer` with a model, a `Material`
or `Sprite` with a picture, an `AudioSource` with a clip — and the property
panel's **first** card is "Import settings", named after the FILE rather than
the entity (`editor/import_card.zig` decides which asset; `drawer_import.zig`
draws it).

It shows the keys that kind has: colour space, filter, mipmaps and the sheet
grid for a texture (with **Auto-detect the grid**, which runs the same
`detectGrid` the importer does and turns mipmaps off when it fires); scale, up
axis and merge for a model; loop points and normalise for a sound. **Every row
is a live key**: the loader, the physics and the mixer act on all
eleven, so none is drawn quiet any more, and each tooltip says what the key does
to the thing on screen — the model rows until then were dimmed with "not
honoured by the loader yet", because a panel that showed an ignored key like a
working one would have been lying. A value `import_settings.write` refuses (a
scale of 0, a loop that ends before it starts) is not written, and the strip
says the settings could not be written.

Every committed field writes the sidecar through `import_settings.write` (which
encodes only what differs and DELETES the file when nothing does), drops what
the renderer derived from the file so the picture changes on the next frame, and
becomes **one `edit:` checkpoint** captioned *Set crate.png filter to nearest* —
through `noteEditKeyed`, so a number retyped twice is one checkpoint, exactly
like every other field in the drawer.

It is the panel's first card, above the components, for two reasons: it is what
a person who just dropped an asset came for, and the panel's LAST card is the
one that falls below the fold on a short drawer.

### `/assets`

A transient sheet over the picture (never a browser), opened by `/assets`
in the chat — `/assets unused` opens on exactly the deletable files — and listed
in the `F1` sheet. Every row is one `ops.listAssets` answer: a thumbnail or the
kind's icon, the file's name, its folder, its size, how many files use it, and a
`settings` badge when it has a sidecar.

- **click a row** → select every entity that names that file and close. The scan
  is generic (every string field of every component), like the where-used count;
- **Delete unused** → a confirmation card, then a version, then `ops.removeAsset`
  per unused file, so Undo brings them back; where no version can be saved, nothing is
  deleted, and a file that no version holds (`.gitignore` leaves it out, or it is in a
  repository of its own) is kept. The op refuses a file that gained a user in between, and
  the sheet says how many it kept or could not delete;
- **Reveal** → the platform's file manager, on the current row;
- **Re-import** → exactly what a hot reload does, through the same door
  (`Session.onAssetChanged`): the renderer's cached texture or mesh, the
  collision geometry built from a model and the sounds playing a clip are
  dropped, and the thumbnail with them, so the next frame reads the file again;
- **up/down/Home/End/Enter/Esc**, and a filter field whose one special word is
  `unused`.

**Thumbnails** are derived once into `.zigame/thumbs/asset-<hash>.png` and held
for the session (`editor/asset_thumbs.zig`, the shape `history_thumbs.zig`
uses). A **texture** is box-filtered down from its own pixels — no GPU, so it
works headless; a **model** is rendered through the same `ops.Renderer` the
screenshot op uses, over a scratch world holding the mesh, a light and a camera
framed on the model's measured bounds. A sound, a font and a material have no
picture and draw the kind's icon, which is information where a grey square would
be noise.

## The art pipeline

> Blender is set up for the person and the agent drives it; a third-party service is used only
> when asked, with the person's key.
> The engine half is `src/blender/` and `src/ops/blender_ops.zig` + `art_ops.zig`; the
> Python the engine ships is `src/blender/scripts/` (embedded, one table:
> `scripts.zig`); the card is

A character is made in **Blender** — described, modelled, rigged and animated by the
agent — and comes into the game as a glTF under `assets/`, checked at every stage with
numbers. Blender runs on this machine; nothing leaves it (docs/PRIVACY.md). A generation
service (text-to-3D, motion, images) is never the default path: the agent uses one only when
the person asks, with the person's own key, and each one is listed in PRIVACY.md —
Tripo is the one there is ("Tripo" above). Every pipeline stage runs locally.

### Setting up

The setup is one op, `setup_blender`, the person's alone (never an MCP tool; `/blender`, the
card, `zigame blender <dir> setup`, Settings → Art tools):

1. **Find Blender** (`blender/discover.zig`): `ZIGAME_BLENDER`, then `PATH` (absolute entries
   only, never the working directory), then zigame's per-user tools folder
   (`%LOCALAPPDATA%\zigame\tools\blender\`, `$XDG_DATA_HOME/zigame/tools/blender/`), then
   Windows' `Program Files\Blender Foundation\Blender <X.Y>` (the newest) and Steam's, macOS'
   `/Applications/Blender.app`, Linux's snap and Flatpak exports. Its version is what
   `blender --version` prints. The machine-wide places are joined under `Env.system_root`,
   which only the process's own environment sets (`/`): an `Env` a test builds never looks at
   the machine, or a Mac with Blender in `/Applications` found it from "an empty sandbox"
  . On NixOS the dev shell's Blender is nixpkgs' 5.2.2, found on `PATH`.
2. **Or install it** (`blender/install.zig`): the current LTS — **5.2.2** on 2026-09-28 — from
   `download.blender.org`, the portable zip (Windows) or tar.xz (Linux). The archive is held
   in memory and its **SHA-256 compared with the one blender.org publishes** for that file
   (`blender-5.2.2.sha256`, copied into the engine's pin — a checksum fetched from the same
   server as the archive would prove nothing), then its size, then unpacked beside the
   install folder, its Blender asked `--version` (it must say the pinned version), and only
   then renamed into place. A refusal keeps nothing. **Never onto PATH**, no administrator
   rights; `find` looks in the tools folder itself. macOS ships only a `.dmg`, which the
   engine does not attach: a Mac installs Blender from blender.org and it is found in
   `/Applications`.
3. **Write and enable zigame's add-on** (`blender/addon.zig`) into that Blender's user scripts
   (`%APPDATA%\Blender Foundation\Blender\<X.Y>\scripts\`, `~/.config/blender/<X.Y>/scripts/`):
   `addons/zigame/__init__.py` + `lib.py` and `startup/zigame_startup.py`, which enables the
   add-on whenever Blender starts. `blender_status` reports the add-on installed only when the
   files are byte for byte this engine's, so a newer engine's card offers to update it.

### The doors

| Door | How |
| --- | --- |
| Click | `/blender` (the card: status, Install / Enable add-on, Check again), Settings → Art tools |
| CLI | `zigame blender <dir> status \| setup [--force] \| run [script.py] --file art/x.blend [--stage S] [--params {…}] [--background] \| stage S art/x.blend [--params {…}] [--spawn {…}] \| stages [S] \| render art/x.blend [--views a,b] [--size WxH] \| export art/x.blend [--to assets/….glb] \| check mesh\|rig\|animation art/x.blend`, each with `--json` |
| MCP | `blender_status`, `blender_run` (a script: **asks the person**, who may choose "always"; refused in an untrusted project and by a read-only turn), `blender_stage` (a shipped stage, headless: no approval), `blender_stages`, `blender_render`, `blender_export`, `art_check_mesh`, `art_check_rig`, `art_check_animation` — **no `setup_blender` tool** |

Behind every door are seven ops on the Session: `blender_status`, `setup_blender` (in
`api.forbidden_tool_names`: it downloads a program), `blender_run` (a script or a shipped stage
against `art/<name>.blend`; `blender_stage` is its stage half), `blender_stages` (no Blender, no
Session), `blender_render`, `blender_export` and `artCheck(kind, …)`, the one
op behind the three `art_check_*` tools.

A refusal — no Blender, an untrusted project, a file outside `art/`, a stage nobody knows —
is an **answer** (`ok: false`, the reason in `refused`), never an error: the tool's text says
what to do, and the chat opens the setup card when the reason is
`blender_ops.not_set_up_sentence` (Blender is not set up). Only what could not be started or
read at all is an `api.Error`. Every answer is an arena the caller frees with its `deinit`.
`--json` on the command line prints exactly what the tool answers (`ops/blender_json.zig`).

### How a job runs (`blender/bridge.zig`)

A job is a folder the engine writes under `.zigame/blender/jobs/`: `bootstrap.py` (the
runner), `lib.py` (the shared library), `script.py` (what runs), `params.json`
(`zigame.params`) and every pipeline stage under `pipeline/` (so a script can call
`zigame.stage("uvs", {...})`). The script runs with a `zigame` object in scope —
`zigame.params`, `zigame.result(value)` (the answer, printed as JSON between two marker
lines the engine finds in stdout), `zigame.out`, `zigame.file`, `zigame.project`,
`zigame.lib`. Two ways:

- **Headless**: `blender --background [file] --disable-autoexec --python-exit-code 2 --python
  <job>/bootstrap.py -- --job … --kind … --out … --file … --save 0|1 --project …`.
  `--disable-autoexec` is the rule that **no code inside a `.blend` runs** — only the engine's
  script, or the one the person approved. A file that does not exist yet runs in the factory
  scene and is saved at the end. Renders, exports and the checks always run this way.
- **The connected window**: a Blender with the add-on listens on `127.0.0.1` at a port the OS
  picked and writes `{port, token, pid, blender, file}` into `blender-session.json` in
  zigame's per-user config folder (readable by this user only). `blender_run` sends the job
  there (one JSON line with the token; the add-on refuses any other) and it runs on
  Blender's main thread, so the person watches the model change. A session file whose port
  does not answer is stale and ignored; `background: true` skips the window.

A job that fails keeps its folder for reading (the log names it); one that succeeds is
removed. A stage's parameters are checked before Blender starts ("A stage's parameters" below).

### Side by side (`ops/blender_background.zig`)

In the editor, in `zigame mcp` and in a lane's worker every Blender call is a **job**. The
owner thread checks and plans it (the file, the trust, the stage and its parameters, Blender
found), Blender runs on a worker thread with its own `Io` and arena that touches no Session
and no World, and `Jobs.step` takes in what it made on the owner thread, once a frame. The
editor draws on meanwhile. A command, and one typed in the chat, runs its Blender in line.

- **As many at once as the machine takes.** One fewer than its threads, eight at most, and one
  more only while 2 GB of memory stay free beside 1 GB for it and for each that has just
  started. One always runs. Each is its own process with its own job folder. The editor and
  each lane's worker are processes of their own, so they count together: a job holds one of
  eight locked files in the per-user tools folder while its Blender works
  (`blender/seats.zig`).
- **In order where it matters.** Two jobs on one `.blend`, or that write one model, run in the
  order they were asked for, and so does one that names a file another writes, in its
  parameters or its script.
- **`blender_stage` answers once its job has its place**: `started` and the job's number. An
  agent CLI sends the calls of a tool that changes things one after another, each after the
  answer to the one before, so eight stages that waited for Blender took as long as eight.
  `"wait": true` waits for the end. **`lods` and `report` wait by themselves**: their answer
  (the fields to set, what the file holds) is what they are run for, and `"wait": false` sends
  them off like the others. `blender_run` waits unless it is told `"wait": false`.
- **What a job came to** is a line on the agent's next answer, whatever tool that is
  (`[blender] Job 3, rock, is done (1.9 s): assets/models/rock.glb, 1422 triangles, 0.73 x 0.58
  x 0.69 m.`), or Blender's own words when it failed. One that was killed (a computer whose
  memory runs out does that), that crashed or that was still at work after twenty minutes is
  said to be that, and not by the last line it printed. A stage that writes a model itself is
  told by that one (`to`: `assets/models/rock_lods.glb`). `blender_status` lists the jobs, and
  with `"job": 3` answers that one whole (`ops/blender_news.zig`).
- **The model stands in the scene at once** (`ops/stage_spawn.zig`): `spawn` on
  `blender_stage` is a row of `place`'s, `{"name": "Fox", "position": [0, 0, 0]}`, or a list
  of rows for copies. The entities are made when the job is asked for, before Blender has
  started, and the answer's `spawned` are their ids, so whoever watches sees the scene fill
  and a camera or a script has its entity. What a row leaves out is filled in: the name (the
  model's, or the file's), the `MeshRenderer` that draws the `.glb`, an `Animator` on
  `idle` for a creature that has one. A row `place` would refuse is refused before Blender
  starts. A model something in the scene draws already gets no second entity, so a stage run
  again with other parameters only makes its model again.
- **Until it is made, a plain grey box of about its size stands there**
  (`blender/stage_box.zig`; "Loading in the background"), and no log line calls the file
  missing. When it will not come, because the stage failed or was stopped, the box goes and
  the entity stays, drawn by nothing: the job's line names it (`Rock (entity 12) stands in the
  scene without its model: make it again, or destroy the entity.`).
- **A call that needs a file a job is still writing waits for that job and no other**
  (`ops/blender_wait.zig`): one that names the `.blend`, its `.glb` or the model the stage
  writes itself (`render_asset`), a `place` that stands something on the ground by its size, a
  line of Lua that plays its clips, and a picture or a step of the game when the open world has
  that model. One that only says which model an entity wears (`spawn`, `set_component`,
  `place`) goes on. A checkpoint, `check`, `run_tests` and a build read every file, so they
  wait for all of the agent's jobs. Every other call goes on.
- **A stage makes the file's `.glb` in the same Blender**: once the `.blend` is saved it is
  read back and exported into the job's folder, and the engine moves it into place whole. The
  file is the one a second Blender would write, without that one's start.
- **A turn ends when its models are in** (`editor/chat_turn_end.zig`), so its checkpoint has
  them. The chat's Blender card has a row for each job meanwhile.
- **Their end.** Stop, a cancelled turn and an agent that is gone end the agent's jobs, and
  closing ends every one. A Blender whose engine crashed ends itself within a second
  (`lib.end_with_parent`; on Windows its job object ends it).

`blender_background_tests.zig` holds the stand-in Blender and counts what runs at once;
`editor/blender_turn_tests.zig` plays a turn that makes eight models.

### The stages and their checks

The character workflow is a library of Blender scripts the agent reuses, each a
`blender_run` **stage** with a params object (`src/blender/scripts/pipeline/`):

| Stage | What it does | Check |
| --- | --- | --- |
| `base_mesh` | a stylized humanoid from a parameter set (`height`, `head_size`, `shoulder_width`, `hip_width`, `arm_length`, `leg_length`, `limb_thickness`, `subdivisions`): a vertex skeleton with a Skin modifier — manifold by construction, one piece, symmetric — subdivided and smoothed; the landmarks kept on the object for the rig | `art_check_mesh`: triangles against `triangle_budget`, quads/n-gons, non-manifold edges, facing flips, loose parts and scraps, left-right symmetry, topology, UVs, materials, bounds ("The stage checks" below) |
| `retopo` | under the triangle budget (Decimate, symmetric; `method: remesh` first when asked), doubles merged, normals consistent, smooth | `art_check_mesh` |
| `uvs` | Smart UV Project | `art_check_mesh` (`has_uvs`) |
| `materials` | flat colour-ID materials per region (`colors`: skin, top, bottom, shoes, hair) assigned by the landmarks, and the same colours as the `Col` vertex colours the exporter writes as `COLOR_0` — toon masks | — |
| `rig` | a 17-bone game armature fitted to the landmarks (hips, spine, chest, neck, head, upper_arm/forearm/hand, thigh/shin/foot per side), automatic weights, every vertex limited to 4 influences and normalised | `art_check_rig`: bones, deform bones, most influences on a vertex (the engine skins 4), unweighted and unnormalised vertices, and every deforming bone bent and measured, the worst poses rendered to `.zigame/blender/checks/<name>/rig/` (below) |
| `poses` | two looping actions: `idle` (breathing, a sway) and `walk` (legs and arms in opposition, hips bobbing, the root advancing one stride a cycle so a planted foot stands still in the world); each keyed so its last pose is its first | `art_check_animation`: per clip its frames and seconds, the loop seam (the largest bone rotation between last and first frame), foot sliding (a planted foot's world speed, against the root's motion; a foot is every bone whose name starts with `foot`, listed as `feet`) or, for an in-place clip, the treadmill speed the game must match, and the root motion |
| `export` | glTF into `assets/` (skins, every action as a clip, morph targets, vertex colours, 4 influences) | the engine's own loader reads it back |
| `character` | every stage above but export, in order, answering each one's numbers | — |
| `report` | what the file holds | — |
| `lods` | **levels of detail sized by on-screen error** (below: "Levels of detail"): each shown mesh reduced as far as its surface stays within `levels` pixels at the closest `view` — no triangle count — UV seams and material borders kept, into one `.glb` with nodes `LOD0` (the detailed mesh), `LOD1`, `LOD2`; answers each level's triangles and largest deviation in mm and pixels, the swap distances and the `MeshRenderer`/`Lod` fields to set; the `.blend` is not changed | the answer's own numbers; the engine's loader reads the `.glb` |
| `creature` | **made to a bar** (below): a stylised creature or character from a JSON description — `preset` `fox`, `cat` (quadrupeds) or `kit` (a chibi biped), with `shape`, `palette` and `features` laid over the preset's key by key, `scale` metres a unit, `triangle_budget` (12,000); one smooth sculpted body with a face, ears and a tail, rigged, `idle`/`run`/`jump` in place | all three, green |
| `rock` | a chunky faceted stone (`size`, `facets`, `bevel`, `moss`), lighter on top | mesh (static: rig and animation answer an info) |
| `island` | a floating island chunk (`radius`, `height`, `lobes`, `lip`, `hummocks`): a grass top with a soft lip, a dirt band, then an inverted mountain of chunky faceted pieces — a cliff band tapering fast into the main spike, smaller spikes hanging off its sides; its origin the grass top's rim centre | mesh |
| `tree` | `kind` `round` (a canopy of puffs, branches) or `pine` (scalloped tiers) on a flared, leaning trunk; with `sway` (default) three bones and a looping `sway` clip | all three |
| `bush` | a cushion of leaf puffs lit on the crowns, `berries` as closed pieces on its surface | mesh |
| `crystal` | `count` glowing faceted gems (flat-shaded on purpose) out of a small rock, `glow` the emission | mesh |
| `lantern` | a ribbed glowing paper lantern turned on a lathe, `style` `hanging` (a ring, a tassel) or `standing` (a post) | mesh |

Every made-to-a-bar stage also takes `name`, `palette` (`#rrggbb` per region) and
`triangle_budget`, and all but `creature` (described) and `lantern` (turned) a `seed` (another
seed, another of the family); each answers `triangles` against its budget, `smoothness` and
`silhouette` (below) with what it built. `blender_stages` with a stage lists every parameter it
takes ("A stage's parameters" below).

`blender_render` is how the agent LOOKS between stages: `front`, `back`, `left`, `right`,
`top`, `three_quarter` or a `turntable` (N frames round the model), Workbench-shaded with an
outline, to PNGs under `.zigame/blender/renders/<name>/` — never project content.

The scripts span Blender 4.2 LTS and 5.x: actions are read through `lib.action_fcurves`,
assigned with `lib.assign_action` (5.x's slotted actions need the slot bound) and ranged with
`lib.set_action_frame_range`; the exporter's options are filtered by what this Blender knows.

#### The stage checks

Each check answers its numbers whether or not anything fails, then findings against them;
`params` (MCP) or `--params` (CLI) is a JSON object of thresholds merged over the defaults.
After CharLab's harness (`harness/topology.py`, `harness/deform.py`, `harness/grades.py`).

**`art_check_mesh`** (`checks/mesh.py`), on the evaluated mesh:

| Number | What it is | Finding |
| --- | --- | --- |
| `triangles`, `quads`, `ngons` | the faces, triangulated | err over `triangle_budget` (20,000); info for n-gons |
| `non_manifold_edges`, `boundary_edges` | edges not on exactly two faces | err, split into open, on three or more faces, and wire |
| `topology.facing_flips` | edges whose two polygons run them the same way: one faces inward | warn |
| `topology.open_edges`, `topology.edges_on_3_or_more_faces` | holes; internal faces and fins | (the non-manifold err) |
| `topology.pieces`, `largest_pieces`, `scraps` | polygons joined across two-face edges; pieces of `scrap_polygons` (5) or fewer | warn for scraps |
| `loose_parts`, `declared_parts` | connected pieces, against the object's `zigame_parts` (1) | warn |
| `symmetry` | the largest and mean distance from each vertex mirrored in X to a vertex, and `paired_share` within `symmetry_tolerance` (5 mm) | warn, unless `zigame_symmetric` is false |
| `topology.quad_share`, `regular_share`, `inner_vertices_by_valence` | the polygons by size; inner vertices meeting the regular count of edges (4 on a quad mesh, 6 on triangles) | — |
| `has_uvs`, `materials`, `bounds` | | warn with no UV map |

glTF stores triangles only. A generator that writes each polygon as a fan from its first
corner (Tripo; Blender's importer keeps the triangles in order) can be read back:
`polygons` `auto` (the default) reads fans when every face is a triangle and at least a quarter
of them continue a fan, `fans` or `faces` force it. A mesh read from fans is first welded by
position (`weld_distance`, 0.01 mm), since the importer splits vertices along UV seams, and
`topology.read_from`, `fan_share` and `welded_vertices` say so. The shipped dev assets measure
0 flips, 0 open edges and 0 scraps; the `character` hero is 100 % quads with 98.6 % regular inner
vertices.

**`art_check_rig`** (`checks/rig.py`): the influences (`max_influences` against
`influence_limit` 4, unweighted and unnormalised vertices, each a warn), then a **sweep**
that bends every deforming bone by `angle` (30°) on its own X, Z and Y (twist) axes, both
ways, and skins each pose as the engine does (linear blend, the 4 largest weights normalised;
`sweep.measured_as`). Nothing in it knows a bone's name: a fox, a swarmling, a humanoid and a
301-joint creature are swept alike (the last: 1,806 poses in about 2.7 s here). Per pose
(`sweep.worst`, `sweep.flagged`), around the joint (the bent bone's head; its radius the median
distance to vertices that turn half way; its zone the skin within 1.5 radii):

| Number | What it is | Bounds (info, warn) |
| --- | --- | --- |
| `turned_over`, `turned_share` | triangles whose normal turned past 90° from where the bend carries it (the skin folds through itself), their share of the zone's area | `fold_share` 1 %, 5 % |
| `collapsed`, `collapsed_share` | triangles not turned that shrank under `collapse_ratio` (0.2) of their area (a pinch, a candy wrapper) | `collapse_share` 1 %, 5 % |
| `volume_ratio` | the zone's cone volume about the joint, posed over rest; only where the zone wraps the joint (half its sphere or more), else null | `volume_tolerance` 0.15, 0.3 off 1 |
| `leaks`, `leak_share`, `leak_max` | vertices owned by a bone the bend does not move that still move more than `leak_move` (0.12 % of the model's largest side, 2 mm on a 1.7 m figure), farther than `leak_reach` (3) joint radii from the joint in a line or from the bone's skin along the surface (a hand's weight on a thigh); their share of the whole skin's area | `leak_share` 0.2 %, 2 % |

The bounds are CharLab's grades, counted by area (a sliver weighs what it shows): past the first
is an info, past the second a warn; a single number is the warn bound alone. The sweep also
answers `bones_bent`, `poses`, `seconds`, `poses_folding` / `collapsing` / `off_volume` /
`leaking`, `poses_to_look_at` (past an info bound only), the most of each share and
`volume_ratio_range`. Measured at 30°: the fox, the swarmling (both LODs), the tree and the
301-joint creature find nothing; the `character` hero's feet lose 16 % of the ankle's volume
bent -X (0.84, an info). With `render_poses`, the `worst` (6) bones are drawn, each in its
worst pose as measured (a copy of the mesh in the engine's skinning, so constraints in the file
hide nothing): grey skin, blue where the bone carries it, orange on what turned over or
collapsed, red on what leaked, from the side that sees most of what went wrong spread across
the picture, labelled with the pose and its numbers; `worst_poses.png` lays them three to a row, `worst_<n>.png` each.

**`blender_render`'s views.** A view is named for the side of the model it shows, so `left` is
the model's OWN left, in `blender_render` and `render_asset` alike (never Blender's Left view,
which looks from -X at a front-facing model's right). In Blender's frame, with the model facing
-Y: `front` from -Y, `back` from +Y, `left` from +X, `right` from -X, `top` from above with the
front at the bottom, `three_quarter` from the front and the model's own left, above; a
`turntable` turns from the front toward its left (frame 1 of 4 is `left`). `art_checks_tests.zig`
renders a cube marked green on its front, red on its own left and blue on top through all six
and a four-frame turntable, and holds each marker to its side of the picture, so a mirrored or
swapped view fails (CharLab's harness rendered "left" mirrored for many experiments).

### A stage's parameters

Each stage's script says what it takes in a strict header under its opening comment
(`blender/stage_params.zig` reads it):

```
# params:
#   size: number[3](>0) = [1.2, 1.0, 0.8] -- width, depth, height (m)
#   palette: object{rock, top, moss} of colour = {...} -- colours over these
#   shape: object -- proportions laid over the preset's, key by key
#   shape.ear_length: number(>0) = fox 0.19, cat 0.1, kit 0.2 -- the ears
```

one line a parameter (`name: type = default -- what it does`, a longer line going on
indented), `# params: none`, or `# params: from base_mesh, retopo, …` for `character`, which runs
those stages with one parameter set.

- **A type** is `string`, `boolean`, `colour` (`"#rrggbb"`, `[r, g, b]`, or a material's
  `{"color": …, "emission": …}`), `number`, `integer`, `number[3]` (three of them), choices
  (`"a" | "b"`), `array of …`, `object` (any keys), `object{a, b}` (these) or
  `object{a, b} of …`. A number's range follows it: `(>0)`, `(0..1)`, `(1..)`.
- **A name with a dot** is a key of the object above it, which then takes those keys and no
  other. A default by preset (`fox 0.19, cat 0.1, kit 0.2`) says what each `preset` of the stage
  has there; a preset it leaves out has no such number.

`blender_stages` (MCP), `zigame blender <dir> stages [stage]` and `/blender_stages` answer the
list of stages with one line each, or one stage's parameters with their types, defaults and
lines, a table's keys under `keys` ("ear_length": "fox 0.19, cat 0.1, kit 0.2; the ears").

**A wrong argument is refused in words, before Blender starts** (`stage_params.refusal`): a key
the header does not say, at the top or in an object, with the nearest name and the keys it takes; a
value of another type or out of its range (`stage rock's size[2] is -3: give a number above 0`);
and a preset turned into a `kind` it has no numbers for, with the keys to give in `shape` or the
presets to start from. A `null` is a key left out. A stage's `to` (`export`, `lods`) must be
`assets/….glb` inside the project. What only the file can say (no mesh of that name, no armature, a
`voxel` too fine for the model's size) the stage's script refuses in words too: it raises
`lib.Refused`, saves nothing and exports nothing. A stage never answers a Python traceback: one that
breaks answers the line under it, and the whole is `stderr.txt` in its job folder.

`stage_params_tests.zig` holds every header to the keys its script reads (`p.get("…")`,
`p["…"]`), every declared key to being read, and every default to the script's own.

### A stage needs no approval; a script asks

`blender_stage` is `blender_run`'s op with a shipped stage and no script, always headless with
autoexec off: only the engine's own Python runs, on a project `.blend` whose own code does
not, so it is in `agent/api.zig`'s `auto_approved_mutators` and goes through without a card
(still refused in an untrusted project and by a read-only turn). A separate tool, not
`blender_run` reading its call's input, because approval is per tool (an approval is for
the tool, never the payload): the allowlist every agent CLI is given is derived from the tool
table, an "Always allow" on `blender_run` keeps meaning scripts, and no bridge has to parse
arguments to decide. `blender_run` with a `script` asks every time, as before.

### A script is kept

Every `blender_run` script is written into the project before it runs, as
`art/scripts/<the .blend's stem>-<n>.py` (`art/scripts/hero-3.py`), numbered after the
highest one there; the same script as the latest is not written twice. The answer's
`script_path` names it, so the person can read what ran and run it again (`zigame blender
<dir> run art/scripts/hero-3.py --file art/hero.blend`), and the turn's checkpoint keeps it.
A refused run keeps nothing.

### A render-only `.blend`

A `.blend` under `art/` that is only rendered (a picture, a scene for a menu) says so in its
sidecar: `art/<name>.blend.export.json` holding `{"export": false}`. The watcher then leaves a
save of it alone instead of writing `assets/models/<name>.glb`, `blender_status` lists it as
exporting nothing, and `blender_export` on it without a `to` refuses and says why (with a
`to`, it exports where it is told).

### Made to a bar

Made art has to look made, not like primitives. The stages
in the table above, from `creature` on, are built a different way, in `lib.py`'s shape kit:

1. **Parts as signed distances**: `Ellipsoid`, `Tube` (a tapered spline), `Cut` (an ellipsoid
   sliced by planes — a stone's facets), `Lathe` (a turned profile, ribbed), `Prism` (a gem),
   `Noisy` (fbm on any of them). Each part builds a closed mesh AND answers its distance.
2. **One surface** (`lib.fuse`): the parts' meshes joined, shifted half a voxel, voxel-remeshed
   and shifted back (a symmetric body never straddles the mirror plane with a voxel row), made
   exactly symmetric when it should be, projected onto the parts' SMOOTH union (the field, so a
   join is a fillet, not a crease), decimated to the budget, triangulated, relaxed, smooth.
3. **Colour regions** (`lib.paint`): rules by part, height, a facing direction or an
   ellipsoid, with a little wobble, later rules over earlier ones; each border is CUT into the
   mesh along the iso-line, so a region is a clean shape, never a jagged run of triangles. Each
   region is a material (the engine's colour) and the same colour is `COLOR_0`.
4. **Normals from the field** (`lib.field_normals`): every corner of the body takes the
   gradient of the field it was sculpted to, so the toon bands and the outline follow the form,
   never the decimate's triangles. Pieces that are their own shapes (eyes, berries, gems) keep
   theirs.
5. **The face and pieces**: eyes, glints and a nose are closed pieces placed by raycast on the
   head (`zigame_parts` declares them for the mesh check; their `COLOR_0` alpha is 0, so they
   draw no ink of their own; `features.anime_eyes` grows the eyes and adds a coloured `iris`,
   a pupil and a second highlight); a bush's berries and a crystal's gems are pieces the same way.
6. **The rig and clips** (`creature`): bones from the description's landmarks, bone-heat
   weights with the face's pieces held rigid to their bone, at most 4 influences; each clip a
   function of time posing every bone (legs by two-bone IK onto where each paw stands, the tail
   as a wave down its chain, a blink), baked to a looping action that stays in place — the game
   moves the character. A tree's sway is weighted by height. A prop without a rig sets
   `zigame_static`: the rig and animation checks answer it green with an info.

**How to judge a render** (what the art recipe tells the agent): the three checks green, then
LOOK at `three_quarter` and `front` — a silhouette that reads at a glance (ears, tail, a
canopy's lobes), no facets or ripples, a face that reads (eyes with a glint, a muzzle), large
clean colour regions — and rebuild with other params when short of it; then see it in the
game's look (`set_art_style`, `screenshot`). The numbers each stage answers keep it from
sliding back: `smoothness.p95_degrees` (the angle between neighbouring faces: a sculpt stays
under ~25°, an eight-sided primitive is 45°; a stone's or a lantern's deliberate edges run
higher, and so do a pine's scalloped rims), `silhouette.solidity` (its area over its convex hull's at the three-quarter view: a
ball is 1, ears, a tail and legs bring it down — the fox is 0.71) and `fill` (it is framed).

What the built defaults measure (Blender 5.2.2, `src/blender/made_art_tests.zig`):

| Stage | Triangles (budget) | p95 | Solidity | Pieces | Rig, clips |
| --- | --- | --- | --- | --- | --- |
| `creature` fox | 11,886 (12,000) | 24.7° | 0.708 | 6 (body, 2 eyes, 2 glints, nose) | skinned, idle/run/jump |
| `creature` kit | 11,910 (12,000) | 26.9° | 0.802 | 6 | skinned, idle/run/jump |
| `creature` kit (`anime_eyes`) | 11,848 (12,000) | 29.6° | 0.802 | 12 (2 irises, 2 pupils, 4 glints) | skinned, idle/run/jump |
| `rock` | 1,438 (1,500) | 24.3° | 0.981 | 1 | static |
| `island` | 3,588 (4,000) | 23.6° | 0.915 | 1 | static, 0.83 as deep as wide |
| `tree` round | 4,436 (5,000) | 21.6° | 0.755 | 1 | 3 bones, sway |
| `tree` pine | 4,878 (5,000) | 52.1° | 0.824 | 1 | 3 bones, sway |
| `bush` | 2,842 (3,000) | 30.7° | 0.950 | 8 (7 berries) | static |
| `crystal` | 806 (2,000) | 54.6° | 0.704 | 6 (5 gems) | static |
| `lantern` | 1,448 (3,000) | 58.6° | 0.910 | 5 | static |

A creature builds in about 30 s, a prop in 2–5 s. ⚠ Two things learnt the hard way: a facet's
bevel must be at least 1.5 voxels (finer, and its edge shades as ripples), and the paint's
border cuts add 10–20 % triangles, so a stage fuses to a share of its budget. In the engine,
the anime style's toon specular dot ignores roughness, so fur under a strong key light can
read as vinyl, and its banding hardens a sun shadow's edge into the shadow map's staircase on a
cliff: engine follow-ups, not the art's. An island is held at least 0.65 as deep as it is wide:
the first one was a pancake on three teeth (0.56).

### Levels of detail (the `lods` stage)

A model made for its close-up is too heavy at a distance, and a fixed triangle budget ruins it:
CharLab's Tripo dealer (201,028 triangles against True Odds' 20,000) cut to its budget by
Blender's plain reduction came out faceted in grey under a light, its hair's strands jagged
cards, its shirt front and waistcoat torn, the rings round its eyes and mouth gone, while
levels sized by what a player could see kept the look. The `lods` stage
(`src/blender/scripts/pipeline/lods.py`) reduces each shown mesh of a `.blend` as far as its
surface stays within a tolerance of the detailed one, the tolerance in **pixels at the closest
view**, and writes the levels into one `.glb` a `Lod` component reads (docs/RENDERING.md →
"Level of detail").

| Param | Default | What |
| --- | --- | --- |
| `view` | `{"distance": 2, "fov": 60, "height": 1080}` | the closest the camera comes to the surface (metres), its vertical field of view (degrees) and the picture's height (pixels): a pixel there is `2 × distance × tan(fov / 2) / height` metres |
| `levels` | `[2, 8]` | one or two pixel amounts: how far LOD1 and LOD2 may move from the detailed surface at that view; they must grow |
| `tolerance` | 1 | the change a player may see as a level swaps in (pixels): sets the distances |
| `camera` | the view's | `{"fov", "height"}` of the game camera the distances are for |
| `objects` | every shown mesh | the meshes; a rigged one is refused (levels for a skinned mesh are not made yet) |
| `to` | `assets/models/<file>_lods.glb` | a `.glb` under `assets/`; not the file's twin `<file>.glb`, which the export on save rewrites |

**What it writes.** One `.glb`: an empty `LODs` with three children, `LOD0` (the detailed
meshes with their modifiers applied, as the twin export has them), `LOD1` and `LOD2`, each node
every part of that level joined, placed as in the file. `assets/models/x_lods.glb#LOD1` names a
level: the `#Node` selector matches a node's own name. **The `.blend` is not changed** — the
levels are made from the detailed model each run. Kept in the file they leaked into its own
export: Blender's glTF exporter writes the objects of an excluded collection, and of every
scene, into the twin.

**The method.** Blender's Decimate in collapse mode — quadric edge collapse, each step removing
the edge whose removal moves the surface least, so detail goes from where the surface is
flattest first — at the strongest ratio whose deviation stays within the level's tolerance,
found by halving on the ratio's logarithm (11 tries; LOD2 starts from LOD1's ratio). The
halving assumes the error grows as the mesh is reduced, and a thin fin breaks that: every plane
at its rim is nearly the fin's, so the collapse cuts it early, at a cost it can barely see, and
the search stopped there (a glove of CharLab's dealer at 90 % of its triangles; the test's
finned ball not reduced at all). So a second halving (ten tries) runs below the first one's
answer, where a try that fails on a few points (at most 256) **holds** the vertices nearest
them, three each, locked like the borders, and runs again at the same ratio, up to four times;
a try that fails on more has gone too far. There a try passes only when it is lighter than the
best so far, since holds can pass a strong ratio by stopping the collapse short (a test post
passed at the floor with 648 of its 956 triangles, where its plain answer was 590), and only
the best's holds stay. Each level holds its own: LOD1's holds, kept, left the post no lighter
at LOD2. A level no lighter than the one before it is that one again. Held only at the try just past the answer
and run again below it, the search met the next fin a step lower, gained under a twentieth and
stopped (six fins 2–4.5 mm thick round the test's ball: 2,210 of its 2,280 triangles; the
dealer's left glove at 9,373 of 10,357), and holds kept from tries that still failed left the
right glove heavier (7,795 triangles where it had reached 4,891). The deviation is the largest distance between the two surfaces as they are drawn, measured
both ways (the detailed mesh's vertices and triangle centres to the level's surface, and the
level's to the detailed one; the triangles are each polygon's own, as the exporter writes
them), in the world, material by material: a colour border that moved counts, and a level that
lost a material fails. A polygon that is not flat (a corner further than a hundredth of the
tolerance from its plane: a wavy cap, a filled opening) is split into triangles first, since
the collapse would triangulate it its own way and move its drawn surface. Sampled at polygon
centres, the test's wavy cap measured 1.6 mm away from itself and its post was never reduced;
on CharLab's dealer no part was. **UV seams, material borders and open edges keep every
vertex**: an inverted vertex group locks them in the collapse (any factor above 0 locks,
measured on Blender 5.2.2), so a texture never smears across an island's edge and a colour
border never moves; a level passes only when every border of the detailed mesh is still
within the tolerance of one of the level's. One way only: where cards meet three or four to an
edge, the collapse turns an edge there into a border at any ratio, 0.41 mm from any border of
the dealer's hair though none moved, and measured both ways the hair was never reduced (the
surface test still holds the new border's faces). Left free, the collapse moved the borders of a 1 m test ball by 44–128 mm
at the same ratios, and holding the freed borders to the tolerance instead reduced it less
than the lock. The price: a model cut into many UV islands keeps their edges' vertices, and
hair made of open cards keeps nearly all of them.

**The answer.** Per level and per object: `triangles`, `ratio`, `largest_mm` and
`largest_pixels` at the view, `border_mm` (how far the detailed mesh's borders moved, to the
micrometre: 0 when kept), `border_edges` (more than the detailed mesh's where the collapse made
a border), `held` (vertices that level's search held), `bent_polygons` (split
first), `tries`, `seconds`; `radius`, the
model's reach from its origin; and the distances. A level swaps in where its largest deviation
is `tolerance` pixels on the camera (`distance_to_surface` = largest ÷ (tolerance × a pixel's size at 1 m)); the `Lod` measures to
the entity's origin, so `distance` adds `radius` and rounds up to the centimetre. A level no
lighter than the one before it is left out. `apply` is what to set, as it stands —
`{"MeshRenderer": {"mesh": "…#LOD0"}, "Lod": {"mesh1": "…#LOD1", "distance1": …, "mesh2":
"…#LOD2", "distance2": …}}`, the `fields` of two `set_component` calls. For an entity scaled by
s, multiply the distances by s.

Measured (the test's model: a UV-mapped ball in two materials split along a wavy border and a
bevelled post with a wavy cap, 4,924 triangles; a metre, 50°, 1080 px, so a pixel is 0.86 mm):
LOD1 at 1 px is 3,406 triangles (0.85 mm, 0.98 px), LOD2 at 4 px 1,614 (3.43 mm, 3.98 px), all
376 border edges kept in both; they swap in at 2.11 and 5.11 m; a few seconds. On a 48 × 24
ball at 2 m, 60°, 1080 px, levels at 2 and 8 px: with a hexagonal fin 0.2 mm thick (2,220
triangles), from nothing reduced to 878 and 432, 53 and 23 vertices held; with six fins 2–4.5
mm thick (2,280), from 2,210 and 2,116 to 938 and 492; beside the patch of the dealer's hair
(2,229), from nothing reduced to 886 and 442, its 138 border edges all in place and one more
made. CharLab's dealer on a copy (201,192 triangles in nine parts; 1.063 m, 42°, 1440 px,
levels at 0.5 and 1 px): LOD1 98,015 triangles (49 %, 0.50 px), LOD2 74,029 (37 %, 1.00 px),
every border in place, swapping in at 2.35 and 2.88 m, in under five minutes. The head went
from 48,316 to 11,324 and 7,892, the hair from 49,123 to 31,202 and 25,630 (its UV islands keep
their 10,686 border edges' vertices), each glove from 10,357 to about 4,000 and 2,900. Before
the second halving and the one-way borders it came to 146,058 and 98,993, the left glove stuck
at 9,373 and the hair not reduced at LOD1.

### `art/` sources and the watcher

`.blend` files live in `art/`, and no build carries them (docs/PACKAGING.md → "What is copied,
and what is not"). Each exports to `assets/models/<name>.glb` by convention, or
to where `art/<name>.blend.export.json` says (`{"to": "assets/enemies/wisp.glb", "object":
"Wisp"}`). The watcher (`project/watcher.zig`, `art/` among its folders) sees a saved `.blend`
and exports it to its twin (`ops/art_ops.zig`), one more job beside the agent's and after them
("Side by side" above), and the model is loaded again wherever it is shown. Files that arrive
together (an undo, a `git pull`) are exported side by side; a file saved again before its turn
is exported once, and the frame waits for none of it. A stage has made its file's `.glb`
itself, so its save is not exported again. Closing the project ends the exports under way:
`.zigame/blender/unexported.json` names those not done, and they are made the next time the
project opens.
A merged lane's `.blend` is exported only when its model did not come with it: the lane
already exported the others (docs/HISTORY.md → "Merging"). ⚠ The export never runs on the
Session's `Io`, which has a single caller, and nothing on the owner thread may wait for one:
a merge with fifteen `.blend` files would hold the editor for as long as Blender takes. A test
sets `blender_host.synchronous_exports` to run it in place, so the twin is there when it looks.
A `blender_export` answers what the engine read in the
file: primitives, skins, clips, morph targets (docs/RENDERING.md → "Morph targets"), and every
warning.

## The engine's own views

`render_asset` draws one model file under `assets/` (a `.glb`/`.gltf`, or one `#Node` of it)
with the engine's OWN renderer: the headless one `zigame screenshot` uses (`gpu/headless.zig`),
which is what will draw the file in the game. Blender reading back its own export forgives
faults the engine shows (CharLab hit three: sparse morphs, default morph weights of 1, and
`alphaMode`/`doubleSided`), so an art job is judged here, on the exported file, before it is
called done (the `art` recipe says so).

**The one file outside `assets/` it draws** is a Tripo job's own model, `art/tripo/<job>/….glb`
(or `.gltf`), so the person sees it the way the engine draws it before `tripo_import` brings it in
("Tripo" above). The renderer's asset cache reads that path where it is and every other
path under `assets/` (`assets/tripo_preview.zig`, the rule both share); `zigame check` still says
a scene or prefab naming one is missing, since a packaged game carries no `art/`.

| Door | Form |
| --- | --- |
| CLI | `zigame asset <dir> render assets/x.glb[#Node] [--views front,left,turntable] [--clip NAME] [--frames N] [--size WxH] [--body] [--out .zigame/<folder>] [--json]` |
| MCP | `render_asset` `{file, views?, clip?, turntable_frames?, width?, height?, body?, detail?, out_dir?}` |
| Chat | `/render_asset <assets/x.glb[#Node]> [--views …] [--clip NAME] [--frames N] [--size WxH] [--body] [--detail]` |

**What comes back.** One PNG per view and one labelled contact sheet (`sheet.png`, the pictures
in order, as near square as the count allows, shrunk by a whole factor past 2048 px) under
`.zigame/captures/views/<stem>[-<node>]/` (`--out` may name another folder under `.zigame/`,
never project content). The tool's answer carries the sheet as an image too, at most 1280 px on a
side, so an agent looks without opening the file. With them, the file's numbers: bounds and size in metres, primitives,
triangles, vertices, each material (base colour, textured, emissive, alpha cutoff,
double-sided), each skin with its joint count, how many morph targets each primitive has and which of
them the file wears, the clips, the looks it offers (`variants`), and the `#Node` names it can pick (`nodes`, each once, in file
order). A face has hundreds of targets in several parts, so the tool names them all, each with its
default weight, only with `detail`; `--json` on the command line always does. The numbers are the drawn part's (`#Node`), read with the
file's import sidecar applied, the way the renderer reads it. Without a GPU the answer still
carries the numbers and says nothing was drawn (`ok: false`). **`views: ["none"]`**
(`--views none`) asks for the numbers alone: nothing is drawn, no GPU is needed, and the answer
is `ok: true` — how an agent learns a model's node and clip names. **`body`** (`--body`) draws
over each view the physics body the character falls with (docs/PHYSICS.md → "A body from a
skeleton"). One call draws at most 2^30
pixels, all its pictures together (16 of 8192x8192, 73 of 3835x3835): past that it is refused,
and the answer says how many of that size it draws, or at what size it draws them all.

**The views, defined once** (`viewAngle` in `ops/asset_render_ops.zig`). glTF's frame: +Y up,
the model facing +Z, so its own left is +X. Each view is named for the side of the model it
shows:

| View | Camera | What the picture shows |
| --- | --- | --- |
| `front` | at +Z, 8° up | the face; the model's own left on the picture's right |
| `back` | at -Z, 8° up | the back; its left on the picture's left |
| `left` | at +X, 8° up | the model's OWN left side; its face points to the picture's left |
| `right` | at -X, 8° up | its own right side; its face points to the picture's right |
| `top` | straight down | the face at the bottom of the picture, its left on the right |
| `three_quarter` | 35° toward its left, 20° up | the face and the left side |
| `turntable` | N frames, 12° up | frame i at 360·i/N, turning from the front toward its left (frame 1 of 4 is `left`) |

This is the one convention for both renderers (the coordinator's ruling, 2026-11-12): a view
is named for the side of the model it shows, so `left` is the model's OWN left in
`render_asset` and in `blender_render` alike, never a viewer's left and never Blender's Left
view (which looks from Blender -X, the model's right).

**The studio.** The model is drawn in a world of its own (the live scene is untouched): the file
at the origin as a `MeshRenderer` naming it draws it, with no `Animator`, so a skinned model
stands at its bind pose (the rest pose a game shows before a clip plays) and a morphed one at
the file's default weights. A camera with a 40° vertical field of view stands at ONE distance
for every view of a model: the nearest from which the whole box fits each named view and a
turntable every 5° with a 10 % margin, so the model is the same size in every picture and the
widest view fills it. Three directional lights (key with shadows, fill, rim) turn with the
camera so every view is lit alike, over an 18 % grey sky; the camera's own `PostProcess` is
off, so the project's grading never reaches these pictures.

**A clip, picture by picture** (`clip`, `--clip Walk`; `ops/clip_picture.zig`). The model plays one
of its clips instead of standing at rest: a clip of its own file, a pose kept beside it or one it
borrows from another model (docs/RENDERING.md → "Bones turned by hand", "Clips from another model"),
by the name an `Animator` plays it by. Every view is a strip of `turntable_frames` pictures (8) from
the clip's start to its end, both of them in it, so a loop that doesn't close shows in its first and
last picture; a pose is one picture. Without `views` it is seen from its left and from
`three_quarter`. The pictures (`left_00.png` …) go to `<stem>-<clip>/`; on the sheet each view begins
a row and each picture says how many seconds in it is, and the answer has the clip's length and those
moments (`clip: {name, seconds, times}`, with `seconds` 0 for a pose). The camera stands where the
model fits at every one of them, so no hand leaves a picture. **The floor** lies at the lowest point
of the model at rest: a foot that sinks into it or floats over it shows, with its shadow. With `body`
the physics body follows the clip. This is how an animation is judged before a scene has it: a walk
that was borrowed, a get-up, a pose.

**Refused, with the reason** (an answer, never an error): a file not under `assets/` (bring it
in with `zigame asset <dir> add` / `import_asset` first; a Tripo download included), not a
`.glb`/`.gltf`, missing, or one the loader refuses; a `#Node` the file lacks (the answer names
the ones it has); an unknown view; a size outside 1–8192 px; an `--out` outside `.zigame/`; a clip
the model hasn't (with the nearest one and the ones it has), or one with `turntable`. At most 16
views and 72 turntable frames a call, and 88 pictures of a clip.

**Tests.** `ops/asset_render_ops_tests.zig` (core): each view's camera looks at the side it
names and the camera frames every box at every aspect; the numbers of a marked model, `#Node`,
the sidecar, a skinned and a morphed file; every refusal; the sheet's layout, labels and shrink.
`ops/asset_render_gpu_tests.zig` (named from `engine.zig`): an asymmetric marked model (a grey
cube with a blue marker on its front, red on its own left, green on top) from every view, each
marker found by colour where the view says that side is — with `left` set the Blender way the
test fails (`left red: 0 pixels`) — plus the files and the sheet on disk and a skinned file
drawn whole and framed.

## What is left

- Thumbnails for a **font** (a specimen line) and a **sound** (a waveform).
- Kits: a **download in the background** with a progress card (today `fetch_asset`
  holds the session's thread for as long as the download takes); finding assets
  (a search over the CC0 libraries, rather than a URL the agent already knows);
  ZIP64 and `.tar.gz`/`.7z` kits.
- The art pipeline: `base_mesh` is not manifold with shoulders under ~0.42 m (the skin
  modifier's clavicle hulls; found making Rei); Rigify (the rig stage builds its own 17-bone armature; a Rigify metarig
  fitted to the landmarks is `rigify: true`, not yet written); a macOS install (the `.dmg`);
  the "Open in Blender" button (today the person opens Blender themselves and the add-on's
  startup script connects it); the shipped `creature` stage makes four-legged and two-legged
  creatures, and one with more legs, Swarmfall's swarmling, is still that example's own
  script (`art/creature.py`); and the retopo stage's decimate opened six non-manifold edges
  on the swarmling (the generator comes in under budget instead).
- Tripo: no rigging or animation through Tripo; the Tripo card has not yet been tried
  against Tripo's real server.
- Texture formats other than PNG and JPEG, and palette, 16-bit or interlaced PNGs.
- What a glTF can ask for and not get: "glTF extensions".

The panel's scroll is **fixed**: the wheel, `Home`/`End`,
`PageUp`/`PageDown` and the scroll bar's thumb all reach the last card, and it
stops the panel's own inset clear of the footer rather than on its hairline
(`src/editor/drawer_scroll_tests.zig`).
The Import-settings card is still drawn FIRST, which is now a statement about
what a person who just dropped a file came to the panel for rather than a way
around the fold.
