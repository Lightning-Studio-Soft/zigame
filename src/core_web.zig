//! zigame-web: the tier of the engine core that compiles for a browser.
//!
//! DECISIONS **D16** ruled the browser build ships after 1.0 and that the core
//! stays browser-clean *now*, so the seam never regresses silently. This root is
//! that guard: `zig build web-check` compiles it for `wasm32-freestanding` and
//! then asserts the produced module imports **nothing** — no libc, no WASI, no JS
//! glue (`src/core_web_tests.zig` parses the import section of the real artefact).
//! Anything that reaches `util/blocking_io.zig` (its `std.Io.Threaded` wants
//! `getrandom`), `std.Io.Dir` (`PATH_MAX`/`NAME_MAX` do not exist on freestanding),
//! `std.Thread` or `std.process` turns into a compile error here.
//!
//! This is **not** the browser runtime. Rendering, audio, physics and scripting are
//! the routes D16 leaves for later (`docs/WEB.md`). What is here is the data layer —
//! ECS, math, the built-in components, the registry-driven scene JSON, the JSON
//! Schema export, the PNG codec, the CLI parser, the ops vocabulary — which a wasm
//! shim can drive as it stands (the spike ran exactly this set in headless Chrome).
//!
//! **Adding a module:** reference it below and run `zig build web-check`. If it
//! mixes pure code with file paths, reference the pure decls only — `serialization`,
//! `schema` and `gltf` below are the worked examples of D16's rule, "a byte-slice
//! API beside the path one". If it cannot be split, leave it out and say why.
const std = @import("std");

// ─── The host-free logger ────────────────────────────────────────────────────
// A browser has no stderr, and std's `defaultLog` locks one: it reads
// `std.Options.debug_io`, which is `std.Io.Threaded`, which wants `getrandom` —
// the exact seam D16 names. So the ring buffer in `ops/log_buffer.zig` is the
// whole logger here (a spinlock, no `Io`), and a shim reads the last 200 lines
// straight out of linear memory.
//
// `record`, not `log_buffer.logFn`: the latter mirrors every line to
// `std.log.defaultLog` first, and that one call chain is enough to pull stderr
// back in. Any module that logs — `runtime/input_map.zig` is the one in this set —
// fails the wasm build without this line.
pub const std_options: std.Options = .{ .logFn = ops.log_buffer.record };

// ─── Math ────────────────────────────────────────────────────────────────────

pub const math = @import("math/vec.zig");
pub const transform = @import("math/transform.zig");
pub const Transform = transform.Transform;

// ─── ECS ─────────────────────────────────────────────────────────────────────

pub const ecs = struct {
    pub const sparse_set = @import("ecs/sparse_set.zig");
    pub const world_mod = @import("ecs/world.zig");
    pub const component_meta_mod = @import("ecs/component_meta.zig");
    pub const component_registry_mod = @import("ecs/component_registry.zig");
    pub const erased_store_mod = @import("ecs/erased_store.zig");
    pub const field_access = @import("ecs/field_access.zig");

    pub const World = world_mod.World;
    pub const Entity = sparse_set.Entity;
    pub const ComponentRegistry = component_registry_mod.ComponentRegistry;
};

// ─── Components (every built-in, and `registerBuiltins`) ─────────────────────

pub const components = @import("components/mod.zig");
pub const spinner = components.spinner_mod;

/// **Screens and widgets** (docs/UI.md): the theme, the strings table, the
/// bindings, the layout pass and the focus walk. A game's UI is arithmetic over
/// components, so it belongs in the browser-clean tier as much as the ECS does
/// — only the PAINTING needs a device, and that is `gpu/hud_dvui.zig`.
pub const ui = @import("ui/mod.zig");

// ─── Scene: cameras, lights, mesh primitives ─────────────────────────────────

pub const scene = @import("scene_mod.zig");

// ─── Scene JSON, byte-slice side only ────────────────────────────────────────
// `scene/serialization.zig` also holds `saveScene`/`loadScene`/`loadSceneDiag`,
// three wrappers over `std.Io.Dir` — in the same file, so laziness alone stops
// protecting us the moment anything references them. Everything below takes or
// returns bytes, which is what a browser has anyway.

pub const serialization = struct {
    const impl = @import("scene/serialization.zig");

    pub const scene_version = impl.scene_version;
    pub const max_scene_bytes = impl.max_scene_bytes;
    pub const LoadError = impl.LoadError;
    pub const Diag = impl.Diag;

    pub const worldToJson = impl.worldToJson;
    pub const componentToJson = impl.componentToJson;
    pub const entityComponentsToJson = impl.entityComponentsToJson;
    pub const writeWorld = impl.writeWorld;
    pub const writeEntity = impl.writeEntity;
    pub const writeComponents = impl.writeComponents;
    pub const writeComponent = impl.writeComponent;
    pub const writeField = impl.writeField;
    pub const worldFromJson = impl.worldFromJson;
    pub const worldFromJsonDiag = impl.worldFromJsonDiag;
    pub const worldFromValueDiag = impl.worldFromValueDiag;
    pub const applyComponentJson = impl.applyComponentJson;
    pub const applyComponentJsonDiag = impl.applyComponentJsonDiag;
    pub const applyComponentJsonText = impl.applyComponentJsonText;
};

// ─── Prefabs ─────────────────────────────────────────────────────────────────
// Expansion and collapse of prefab instances: pure over
// a `Reader` the host supplies, so a browser build expands them the same way.

pub const prefab = struct {
    const impl = @import("scene/prefab.zig");

    pub const loadDocument = impl.loadDocument;
    pub const loadText = impl.loadText;
    pub const writeDocument = impl.writeDocument;
    pub const instantiate = impl.instantiate;
    pub const makePrefab = impl.makePrefab;
    pub const finishMake = impl.finishMake;
    pub const applyPrefab = impl.applyPrefab;
    pub const finishApply = impl.finishApply;
    pub const reload = impl.reload;
    pub const revert = impl.revert;
    pub const describe = impl.describe;
    pub const infoJson = impl.infoJson;
    pub const detachCopies = impl.detachCopies;
};

// ─── JSON Schema export, byte-slice side only ────────────────────────────────
// `schema.exportAll` writes the `.zigame/schema/` folder; the generators return
// strings and belong here.

pub const schema = struct {
    const impl = @import("schema/schema.zig");

    pub const draft = impl.draft;
    pub const id_prefix = impl.id_prefix;
    pub const scene_file_name = impl.scene_file_name;

    pub const componentSchema = impl.componentSchema;
    pub const sceneSchema = impl.sceneSchema;
    pub const writeComponentBody = impl.writeComponentBody;
    pub const writeFieldSchema = impl.writeFieldSchema;
};

// ─── Assets: glTF from memory, and the asset-path conventions ────────────────
// `gltf.loadFile` / `gltf.FileResolver` read from disk; `parse` takes the bytes a
// browser already has (fetch, drag-and-drop, an embedded bundle).

pub const gltf = struct {
    const impl = @import("assets/gltf.zig");

    pub const glb_magic = impl.glb_magic;
    pub const glb_version = impl.glb_version;
    pub const json_chunk = impl.json_chunk;
    pub const bin_chunk = impl.bin_chunk;
    pub const max_file_bytes = impl.max_file_bytes;
    pub const max_node_depth = impl.max_node_depth;

    pub const Error = impl.Error;
    pub const Diag = impl.Diag;
    pub const Resolver = impl.Resolver;
    pub const Material = impl.Material;
    pub const Image = impl.Image;
    pub const Primitive = impl.Primitive;
    pub const Model = impl.Model;

    pub const parse = impl.parse;
    pub const encodeGlb = impl.encodeGlb;
    pub const percentDecode = impl.percentDecode;
};

pub const asset_path = @import("assets/asset_path.zig");

/// The sample glTF/GLB/PNG builders. They return bytes (only `fixtures_main.zig`
/// writes them to disk), which makes them the byte-slice partner of `gltf.parse`
/// and `png` — and a browser demo needs no files to have something to load.
pub const fixtures = @import("assets/fixtures.zig");

// ─── Images ──────────────────────────────────────────────────────────────────

pub const png = @import("image/png.zig");
pub const jpeg = @import("image/jpeg.zig");
/// Either of the two, by its bytes: what every texture goes through.
pub const picture = @import("image/picture.zig");
/// Radiance `.hdr` panoramas: bytes in, floats out (an `Environment`'s HDRI).
pub const hdr = @import("image/hdr.zig");

// ─── The environment: sky, image-based lighting, presets, fog ────────────────

/// Pure maths over the `Environment` component (docs/RENDERING.md ->
/// "Environment"); the GPU half is host-side.
pub const environment = @import("environment/environment.zig");

// ─── Sounds and music made for the game ──────────────────────────────────────

/// The synthesiser, the sound-effect generator, the composer, the recipe
/// sidecar and the WAVE writer (docs/AUDIO.md -> "Making sounds and music"):
/// samples and bytes, no files, so a browser makes the same sound.
pub const sound_design = @import("sound_design/sound_design.zig");

// ─── The ops vocabulary, the log ring, the thread hop ────────────────────────
// `ops/ops.zig` (the `Session`) is host-side — it owns a `Project`, a watcher
// thread and screenshots — so only the contract and its two support types are here.

pub const ops = struct {
    pub const api = @import("ops/api.zig");
    pub const log_buffer = @import("ops/log_buffer.zig");
    pub const mailbox = @import("ops/mailbox.zig");
};

// ─── Project: the manifest, the templates, the agent files ───────────────────
// `project/project.zig` (paths, `std.process`), `validate.zig` and `watcher.zig`
// (a thread) are host-side and stay out.

pub const project = struct {
    pub const manifest = @import("project/manifest.zig");
    pub const templates = @import("project/templates.zig");
    pub const agent_files = @import("project/agent_files.zig");
};

// ─── Command line, input mapping, the worker pool ────────────────────────────

pub const cli_args = @import("cli/args.zig");
pub const input_map = @import("runtime/input_map.zig");
pub const thread_pool = @import("util/thread_pool.zig");

// ─── The C ABI a browser shim links against ──────────────────────────────────

/// Bumped when the exported surface changes; a shim reads it before anything else.
pub const abi_version: u32 = 1;

/// The real export surface for now — enough that the artefact is a `.wasm` with a
/// dynamic symbol table (`-fno-entry` + `rdynamic`) rather than an object file.
/// The rest of the ABI arrives with the shim (D16 ships the browser build after 1.0).
export fn zigame_web_version() u32 {
    return abi_version;
}

// ─── What the check actually compiles ────────────────────────────────────────

/// The tier. Adding a module here is what puts it under the check.
const tier = .{
    math,          transform,   ecs,    components, scene,
    serialization, schema,      gltf,   asset_path, fixtures,
    png,           picture,     ops,    project,    cli_args,
    input_map,     thread_pool, prefab, hdr,        environment,
    sound_design,
};

/// Never called, and not part of the ABI: it exists so the linker **emits** the
/// tier instead of merely analysing it. That is what gives the zero-import
/// assertion its teeth — an unresolved symbol (a stray libc `memcpy`, a C library,
/// a JS callback) only becomes a wasm import once the code is actually generated.
/// A comptime-only reference block compiles the tier and produces a 101-byte
/// artefact that imports nothing because it contains nothing.
export fn zigame_web_link_check() void {
    inline for (tier) |namespace| walk(namespace, 6);
}

/// Where the addresses go. A global, so the optimiser cannot fold the walk away.
var sink: usize = 0;

/// Depth-limited recursive `refAllDecls`, with the address of every concrete
/// function taken so it is emitted.
///
/// Two Zig-master facts make a hand-written version necessary:
/// `std.testing.refAllDecls` returns immediately outside a test build
/// (`if (!builtin.is_test) return;`), so in this root — a plain executable — it
/// would reference nothing at all; and it was never recursive, so a namespace
/// reached only through a re-export would go unanalysed and a host-only call
/// inside it would not fail the build. Referencing a function forces its body to
/// be analysed, which is the point: a `blocking_io` call hides in a body, not in
/// a signature.
///
/// Generic functions are skipped (no address without an instantiation) and so are
/// `inline` ones (they have no address at all); both are still analysed wherever
/// a concrete caller instantiates them. `@TypeOf` never evaluates its operand, so
/// the type test costs nothing at runtime and no constant is copied onto the stack.
fn walk(comptime T: type, comptime depth: u8) void {
    if (depth == 0) return;
    @setEvalBranchQuota(2_000_000);
    inline for (comptime std.meta.declarations(T)) |name| {
        const Decl = @TypeOf(@field(T, name));
        if (Decl == type) {
            switch (@typeInfo(@field(T, name))) {
                .@"struct", .@"enum", .@"union", .@"opaque" => walk(@field(T, name), depth - 1),
                else => {},
            }
        } else if (@typeInfo(Decl) == .@"fn") {
            // Master moved the calling convention to `Fn.attrs.@"callconv"` and made
            // it a tagged union, so it is a `switch`, not a `!=`.
            const info = @typeInfo(Decl).@"fn";
            const is_inline = switch (info.attrs.@"callconv") {
                .@"inline" => true,
                else => false,
            };
            if (!info.is_generic and !is_inline)
                sink +%= @intFromPtr(&@field(T, name));
        } else {
            _ = &@field(T, name);
        }
    }
}
