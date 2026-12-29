//! The files the engine writes into every project for a coding agent:
//! `.claude/CLAUDE.md` and `AGENTS.md` (the guide) and `.mcp.json` (how to
//! reach the engine's MCP server). Regenerated on open and create, and on
//! demand by the `write_agent_files` op (`zigame agent-files`), so the guide
//! matches the engine that will read the project.
//!
//! **The guide is a block, not a file** (docs/PROJECT_FORMAT.md → "The agent
//! guide"). Everything the engine writes sits between a stamped opening line
//! and a closing one:
//!
//! ```
//! <!-- zigame:guide engine=1.0.0 digest=1f2e3d4c5b6a7980 | … -->
//! # My Game — a zigame project
//! …
//! <!-- /zigame:guide -->
//! Anything the person writes above or below the markers is theirs, and
//! regenerating keeps it byte for byte.
//! ```
//!
//! The stamp is the engine version and a digest of every description the
//! guide is built from (`descriptionsDigest`: the whole block rendered for a
//! neutral project, so a changed component tooltip, tool description, recipe or
//! sentence of prose all change it). `zigame check` compares the stamp with the
//! running engine and warns, once, when the guide is older (`inspect`,
//! `writeStaleWarning`).
//!
//! Pure: rendering, merging and reading a stamp touch no file (the web tier
//! compiles this). `Project.writeAgentFilesReport` does the I/O.
const std = @import("std");
/// A browser game writes no project files, so none of these are in its download.
const web = @import("builtin").cpu.arch.isWasm();
const manifest_mod = @import("manifest.zig");
const components = @import("../components/mod.zig");
const ops_api = @import("../ops/api.zig");
const component_meta = @import("../ecs/component_meta.zig");
const recipes = @import("agent_recipes.zig");
const engine_docs = @import("engine_docs.zig");
const moves_format = @import("../fighting/moves_format.zig");

/// The port `.mcp.json` gets when the caller has none yet. Only `.mcp.json`
/// names a port: the guide never does, so a port that moves leaves the
/// committed guide files as they are.
pub const default_mcp_port: u16 = 4141;

/// The engine version a guide is stamped with (the manifest's own constant).
pub const engine_version = manifest_mod.engine_version;

/// How a guide's state is spelled across the ops contract.
pub const GuideState = ops_api.AgentGuideState;

/// The two files that carry the guide, in the order they are written. The
/// first is the one `check` points at when both are out of date.
pub const guide_files = [_][]const u8{ "AGENTS.md", ".claude/CLAUDE.md" };

/// Every file `Project.writeAgentFiles` writes, project-relative; the folders
/// are the recipe files (`agent_recipes.dir_path`, one `<key>.md` each), the
/// component files (`components_dir`, one `<category>.md` each) and the fighting
/// files (`moves_format.dir_path`) and the engine's docs (`engine_docs.dir_path`).
pub const written_files = [_][]const u8{ "AGENTS.md", ".claude/CLAUDE.md", ".mcp.json", ".zigame/SCRIPTING.md", ".zigame/TESTING.md", recipes.dir_path ++ "/", components_dir ++ "/", moves_format.dir_path ++ "/", engine_docs.dir_path ++ "/" };

/// **The component reference, a file per drawer category** (2026-12-05).
/// The guide printed every built-in with its description and fields — 28.5 KB
/// of a 47.9 KB file — and Claude Code's Read refused the whole guide in one
/// call (finding F10 of the first-hour walk: 16,633 tokens against a limit of
/// 10,000). The guide now names each component under its category and the
/// file that describes them; each file goes in one Read.
pub const components_dir = ".zigame/components";

/// The drawer's categories of the built-in components, in the order the
/// registry first names them: one file each.
pub const component_categories: []const []const u8 = blk: {
    @setEvalBranchQuota(100_000);
    var list: []const []const u8 = &.{};
    for (components.builtin_metas) |meta| {
        const seen = for (list) |category| {
            if (std.mem.eql(u8, category, meta.category)) break true;
        } else false;
        if (!seen) list = list ++ &[_][]const u8{meta.category};
    }
    break :blk list;
};

/// Every category's file, in `component_categories`' order:
/// `components_dir/<category in lower case>.md`.
pub const component_paths: [component_categories.len][]const u8 = blk: {
    var list: [component_categories.len][]const u8 = undefined;
    for (component_categories, 0..) |category, index| {
        var lower: [category.len]u8 = undefined;
        for (category, 0..) |char, at| lower[at] = std.ascii.toLower(char);
        const name = lower;
        list[index] = components_dir ++ "/" ++ &name ++ ".md";
    }
    break :blk list;
};

/// The file that describes the components of `category`, or null.
pub fn componentsPathFor(category: []const u8) ?[]const u8 {
    for (component_categories, component_paths) |known, path| {
        if (std.mem.eql(u8, known, category)) return path;
    }
    return null;
}

/// Write the file of one drawer category: every built-in of it with its
/// description and every field by name (a vector's or colour's JSON shape in
/// brackets), as the guide used to print them all.
pub fn writeComponentsFile(writer: *std.Io.Writer, category: []const u8) std.Io.Writer.Error!void {
    try writer.print(
        \\# {s} components
        \\
        \\Written by the engine. The drawer's {s} group, every field named (a vector's JSON shape in
        \\brackets; a name with `color` is `[r,g,b,a]`). `get_schema` answers type, range and default.
        \\
        \\
    , .{ category, category });
    for (components.builtin_metas) |meta| {
        if (!std.mem.eql(u8, meta.category, category)) continue;
        try writer.print("- `{s}` — {s} Fields:", .{ meta.name, meta.description });
        var written: usize = 0;
        for (meta.fields) |field| {
            try writer.print("{s} `{s}`", .{ if (written == 0) "" else ",", field.name });
            if (shapeHint(&field)) |shape| try writer.print(" ({s})", .{shape});
            written += 1;
        }
        // A row table is a field too, as far as the scene file is concerned: an
        // array of small objects (docs/PROJECT_FORMAT.md -> "Row tables").
        for (meta.rows) |table| {
            try writer.print("{s} `{s}` (a list of {d} {s} rows)", .{ if (written == 0) "" else ",", table.name, table.capacity, table.row_name });
            written += 1;
        }
        try writer.writeAll(".\n");
    }
}

/// A guide file bigger than this is not read (and so not overwritten): it is
/// not one the engine wrote, and a person's file is not clobbered blind.
pub const max_guide_file_bytes: usize = 1 << 20;

/// How the opening line starts. Always at the start of a line.
pub const begin_prefix = "<!-- zigame:guide ";

/// The closing line.
pub const end_marker = "<!-- /zigame:guide -->";

/// The line engines before the stamp wrote under the heading; its promise was
/// that the whole file is overwritten, so a file carrying it is replaced whole.
pub const legacy_marker = "<!-- generated by zigame; edits are overwritten on open -->";

/// `docs/SCRIPTING.md`, embedded at build time (the `scripting_reference` import
/// in build.zig) so every project carries the Lua reference its agent reads.
pub const scripting_reference: []const u8 = if (web) "" else @embedFile("scripting_reference");

/// `docs/TESTING.md`, embedded the same way: the harness reference the project's
/// agent reads before it says "done" (docs/TESTING.md is the source of truth).
pub const testing_reference: []const u8 = if (web) "" else @embedFile("testing_reference");

/// The biggest `.mcp.json` merged rather than written fresh.
pub const max_mcp_json_bytes: usize = 256 * 1024;

/// `.mcp.json` for a server on `port`, keeping everything a person put there:
/// `existing` with `mcpServers.zigame` set, or the engine's own file when
/// there is none or it is not an object (a `mcpServers` that is not an object
/// included). Caller frees.
pub fn mergeMcpJson(allocator: std.mem.Allocator, existing: ?[]const u8, port: u16) error{OutOfMemory}![]u8 {
    const text = existing orelse return renderMcpJson(allocator, port);
    if (@import("../util/json_depth.zig").exceeds(text, 64)) return renderMcpJson(allocator, port);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return renderMcpJson(allocator, port);
    if (parsed != .object) return renderMcpJson(allocator, port);
    var root = parsed.object;
    var servers: std.json.ObjectMap = if (root.get("mcpServers")) |value| switch (value) {
        .object => |object| object,
        else => return renderMcpJson(allocator, port),
    } else .empty;
    var zigame: std.json.ObjectMap = .empty;
    try zigame.put(arena, "type", .{ .string = "http" });
    try zigame.put(arena, "url", .{ .string = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/mcp", .{port}) });
    try servers.put(arena, "zigame", .{ .object = zigame });
    try root.put(arena, "mcpServers", .{ .object = servers });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    std.json.Stringify.value(std.json.Value{ .object = root }, .{ .whitespace = .indent_2 }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// The `.mcp.json` contents for a server on `port`. Caller frees.
pub fn renderMcpJson(allocator: std.mem.Allocator, port: u16) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator,
        \\{{
        \\  "mcpServers": {{
        \\    "zigame": {{
        \\      "type": "http",
        \\      "url": "http://127.0.0.1:{d}/mcp"
        \\    }}
        \\  }}
        \\}}
        \\
    , .{port});
}

/// The port a project's `.mcp.json` names (`mcpServers.zigame.url`), or null
/// when the file does not parse or names another host. The editor binds this
/// port first so the generated files stay byte-identical between opens.
pub fn parseMcpPort(allocator: std.mem.Allocator, bytes: []const u8) ?u16 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const servers = parsed.value.object.get("mcpServers") orelse return null;
    if (servers != .object) return null;
    const zigame = servers.object.get("zigame") orelse return null;
    if (zigame != .object) return null;
    const url = zigame.object.get("url") orelse return null;
    if (url != .string) return null;
    const prefix = "http://127.0.0.1:";
    if (!std.mem.startsWith(u8, url.string, prefix)) return null;
    const rest = url.string[prefix.len..];
    const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const port = std.fmt.parseInt(u16, rest[0..end], 10) catch return null;
    return if (port == 0) null else port;
}

/// The shape a structured field's JSON takes, or null for a scalar: the guide
/// names every field, and prints only the shapes the name does not give away —
/// `get_schema` answers every type, range and default, and the list is read on
/// every turn.
fn shapeHint(field: *const component_meta.FieldDescriptor) ?[]const u8 {
    return switch (field.field_type) {
        .vec2 => "[x,y]",
        .vec3 => "[x,y,z]",
        .vec4 => "[x,y,z,w]",
        .color => if (std.mem.indexOf(u8, field.name, "color") != null) null else "[r,g,b,a]",
        .entity => "entity id",
        .float, .int, .bool, .string, .enum_field => null,
    };
}

// ─── The stamp ───────────────────────────────────────────────────────────────

/// **The digest of every description the guide is built from**: the body
/// rendered for a neutral project (no name, no scene) and every
/// component file and fighting file it points at, hashed. Anything the engine would write
/// differently — a component's description, a recipe's line, a sentence —
/// changes it; a project's own name does not.
pub fn descriptionsDigest(allocator: std.mem.Allocator) error{OutOfMemory}!u64 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    writeBody(&out.writer, "", "") catch return error.OutOfMemory;
    for (component_categories) |category| writeComponentsFile(&out.writer, category) catch return error.OutOfMemory;
    moves_format.write(&out.writer) catch return error.OutOfMemory;
    for (moves_format.examples) |example| out.writer.writeAll(example.text) catch return error.OutOfMemory;
    return std.hash.Fnv1a_64.hash(out.written());
}

/// `digest` as the sixteen lower-case hex digits a stamp spells it with.
pub fn digestHex(buffer: *[16]u8, digest: u64) []const u8 {
    return std.fmt.bufPrint(buffer, "{x:0>16}", .{digest}) catch unreachable;
}

/// Where a guide file's zigame block is, and what its stamp says.
pub const Located = struct {
    pub const Kind = enum {
        /// No zigame block: a person's own file (or an empty one).
        none,
        /// The pre-stamp generated file: replaced whole.
        legacy,
        /// A stamped block.
        stamped,
    };
    kind: Kind = .none,
    /// Byte range of the block, opening line to the end of the closing line
    /// (its newline included). The whole file for `legacy`; empty for `none`.
    start: usize = 0,
    end: usize = 0,
    /// 1-based line of the opening marker (or the legacy one); 1 for `none`.
    line: u32 = 1,
    /// What the stamp says (empty / null when it cannot be read).
    engine: []const u8 = "",
    digest: ?u64 = null,
};

/// Find the zigame block in a guide file. An opening line with no closing
/// line runs to the end of the file (nothing after it can be told apart from
/// the old body).
pub fn locate(text: []const u8) Located {
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, text, search, begin_prefix)) |begin| {
        search = begin + begin_prefix.len;
        if (begin != 0 and text[begin - 1] != '\n') continue;
        const line_end = std.mem.indexOfScalarPos(u8, text, begin, '\n') orelse text.len;
        var found = Located{
            .kind = .stamped,
            .start = begin,
            .end = text.len,
            .line = lineOf(text, begin),
        };
        readStamp(text[begin + begin_prefix.len .. line_end], &found);
        var closing_search = line_end;
        while (std.mem.indexOfPos(u8, text, closing_search, end_marker)) |closing| {
            closing_search = closing + end_marker.len;
            if (closing != 0 and text[closing - 1] != '\n') continue;
            const after = std.mem.indexOfScalarPos(u8, text, closing, '\n');
            found.end = if (after) |newline| newline + 1 else text.len;
            break;
        }
        return found;
    }
    if (std.mem.indexOf(u8, text, legacy_marker)) |legacy| {
        return .{ .kind = .legacy, .start = 0, .end = text.len, .line = lineOf(text, legacy) };
    }
    return .{};
}

fn lineOf(text: []const u8, offset: usize) u32 {
    return @intCast(std.mem.count(u8, text[0..offset], "\n") + 1);
}

fn readStamp(rest: []const u8, found: *Located) void {
    var tokens = std.mem.tokenizeScalar(u8, rest, ' ');
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, "|") or std.mem.eql(u8, token, "-->")) break;
        if (std.mem.startsWith(u8, token, "engine=")) found.engine = token["engine=".len..];
        if (std.mem.startsWith(u8, token, "digest=")) {
            found.digest = std.fmt.parseInt(u64, token["digest=".len..], 16) catch null;
        }
    }
}

/// A guide file measured against the running engine.
pub const Inspection = struct {
    state: GuideState,
    /// 1-based line a diagnostic points at.
    line: u32 = 1,
    /// What the file's stamp says, for the message.
    engine: []const u8 = "",
    digest: ?u64 = null,
};

/// Where `text` (null: no such file) stands against this engine, whose
/// descriptions hash to `current_digest`.
pub fn inspect(text: ?[]const u8, current_digest: u64) Inspection {
    const bytes = text orelse return .{ .state = .missing };
    const found = locate(bytes);
    return switch (found.kind) {
        .none => .{ .state = .no_block },
        .legacy => .{ .state = .legacy, .line = found.line },
        .stamped => .{
            .state = if (std.mem.eql(u8, found.engine, engine_version) and found.digest == current_digest) .fresh else .stale,
            .line = found.line,
            .engine = found.engine,
            .digest = found.digest,
        },
    };
}

/// **The one `check` warning**, in words: what is wrong with the guide and the
/// fix. `path` is the file it points at; `also` is the other guide file when
/// it is out of date too (null otherwise).
pub fn writeStaleWarning(writer: *std.Io.Writer, path: []const u8, inspection: Inspection, also: ?[]const u8, current_digest: u64) std.Io.Writer.Error!void {
    var current_hex: [16]u8 = undefined;
    const current = digestHex(&current_hex, current_digest);
    switch (inspection.state) {
        .stale => {
            var old_hex: [16]u8 = undefined;
            const old = if (inspection.digest) |digest| digestHex(&old_hex, digest) else "unreadable";
            try writer.print("the agent guide is older than this engine's descriptions: it was generated by engine {s} (digest {s}) and this engine is {s} (digest {s})", .{
                if (inspection.engine.len == 0) "?" else inspection.engine, old, engine_version, current,
            });
        },
        .legacy => try writer.print("the agent guide was written by an engine from before guides were stamped, so it is older than this engine's descriptions (engine {s}, digest {s})", .{ engine_version, current }),
        .no_block => try writer.writeAll("this file has no zigame guide block, so the agent is not told how this engine works"),
        .missing, .fresh => return,
    }
    if (also) |other| try writer.print("; {s} is out of date too", .{other});
    try writer.print(". Regenerate it with `zigame agent-files <dir>` or the `write_agent_files` tool (the editor and `zigame mcp` also rewrite it when they start); text outside the zigame:guide markers in {s} is kept", .{path});
}

// ─── Merging a block into a file ─────────────────────────────────────────────

/// A guide file with the new block in it.
pub const Merged = struct {
    /// The whole file. Owned by the caller.
    bytes: []u8,
    /// Bytes of the person's own text kept around the block.
    kept: usize,
    /// What the file was before, against the block's own stamp.
    before: GuideState,
};

/// **Put `block` into a guide file, keeping the person's text.** `existing`
/// is the file (null when there is none) and `block` is `renderGuide`'s,
/// stamped with `digest`:
///
/// - a stamped block is replaced where it stands, everything above and below
///   kept byte for byte;
/// - a pre-stamp generated file is replaced whole (it promised as much);
/// - a file with no zigame block is a person's: the block goes on top and
///   every byte of theirs follows it.
pub fn mergeGuide(allocator: std.mem.Allocator, existing: ?[]const u8, block: []const u8, digest: u64) error{OutOfMemory}!Merged {
    const before = inspect(existing, digest).state;
    const text = existing orelse return .{ .bytes = try allocator.dupe(u8, block), .kept = 0, .before = before };
    const found = locate(text);
    return switch (found.kind) {
        .legacy => .{ .bytes = try allocator.dupe(u8, block), .kept = 0, .before = before },
        .stamped => .{
            .bytes = try std.mem.concat(allocator, u8, &.{ text[0..found.start], block, text[found.end..] }),
            .kept = found.start + (text.len - found.end),
            .before = before,
        },
        .none => .{
            .bytes = if (text.len == 0) try allocator.dupe(u8, block) else try std.mem.concat(allocator, u8, &.{ block, "\n", text }),
            .kept = text.len,
            .before = before,
        },
    };
}

// ─── Rendering ───────────────────────────────────────────────────────────────

/// The agent guide's block for `manifest`: the stamped opening line, the
/// guide, the closing line. Stamped with `descriptionsDigest`. Caller frees.
pub fn renderGuide(allocator: std.mem.Allocator, manifest: *const manifest_mod.Manifest) error{OutOfMemory}![]u8 {
    const digest = try descriptionsDigest(allocator);
    return renderGuideWithDigest(allocator, manifest, digest);
}

/// `renderGuide` with the digest already known (so one write computes it once).
pub fn renderGuideWithDigest(allocator: std.mem.Allocator, manifest: *const manifest_mod.Manifest, digest: u64) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    writeBlock(&out.writer, manifest.name, manifest.default_scene, digest) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeBlock(writer: *std.Io.Writer, name: []const u8, default_scene: []const u8, digest: u64) std.Io.Writer.Error!void {
    var hex: [16]u8 = undefined;
    try writer.print(
        "{s}engine={s} digest={s} | generated from this engine's own descriptions: everything down to the closing zigame:guide line is rewritten on every editor start and by `zigame agent-files`, so write your own notes above or below the two markers -->\n",
        .{ begin_prefix, engine_version, digestHex(&hex, digest) },
    );
    try writeBody(writer, name, default_scene);
    try writer.print("{s}\n", .{end_marker});
}

/// The guide itself, between the markers.
fn writeBody(writer: *std.Io.Writer, name: []const u8, default_scene: []const u8) std.Io.Writer.Error!void {
    try writer.print(
        \\# {s} — a zigame project
        \\
        \\This folder is a **zigame** project: a game made of plain files that the zigame
        \\engine renders and runs. The engine is reachable as the MCP server **`zigame`**, which
        \\the editor connects your CLI to (its address is in `.mcp.json`, never in this guide).
        \\Everything you can do through
        \\the tools you can also do by editing the files; the engine hot-reloads what you save.
        \\
        \\
    , .{name});
    // Runs 7, 8 and 9 searched the whole computer for a doc a file here cites
    // (`find / -name PROJECT_FORMAT.md`); every one is in the project. The
    // folder is git-ignored, and ripgrep skips it unless it is named.
    try writer.print(
        \\**Ask before you read.** `how_to {{"about": "make a door open when the player is near"}}`
        \\(in a shell, `zigame how-to . "..."`) answers in a few lines: the component and its
        \\fields, the Lua function, the tool or the recipe, a real example and where to read more,
        \\or that the engine has no such feature. It takes names too ("Trigger", "zigame.ui", "t.")
        \\and knows this project's own files. Open a guide only at the lines an answer names.
        \\
        \\**A question about zigame itself** ("can I sell my game", "where are the settings") goes to
        \\`how_to` too, never to memory: answer in a few plain words, with where to click.
        \\**A connection the person lacks** (Tripo, Blender, itch.io, a certificate) that would do this
        \\job better is offered once, in one sentence with what it costs, and the work
        \\goes on without it. Keep the answer under "Decisions" in `DESIGN.md` (`- Tripo: offered`,
        \\`- Tripo: yes`, `- Tripo: no`), and never offer again what stands there.
        \\
        \\**Everything you need is in this folder:** a `docs/<NAME>.md` that a file here or a tool
        \\cites is `{s}/<NAME>.md`, the engine's own docs (git-ignored, so name that folder to
        \\search it); never search outside this folder.
        \\
        \\
    , .{engine_docs.dir_path});

    try recipes.writeIndex(writer);

    try writer.print(
        \\## Layout
        \\
        \\- `project.json` — name, engine version, `default_scene` (`{s}`), optional agent settings.
        \\- `scenes/*.json` — scenes: entities with components (format below), validated against
        \\  `.zigame/schema/scene.schema.json`.
        \\- `scripts/*.lua` — behaviour in Lua, attached with a `Script` component.
        \\- `assets/` — models, pictures, sounds and fonts, by project-relative path.
        \\- `prefabs/*.json` — a scene file with ONE root, used as instances (recipe **prefabs**).
        \\- `ui/*.json` — screens: a scene file with a `Screen` root (recipe **screens**).
        \\- `talks/*.talk.json`, `quests/*.quest.json`, `timelines/*.timeline.json` — conversations,
        \\  quests and films (recipe **story**).
        \\- `packages/<name>/` — shared behaviours and prefabs pinned in `project.json`
        \\  (`add_package`, `list_packages`); tune them through their Script fields, never edit them.
        \\- `tools/*.lua` — tools this project gives YOU (`.zigame/SCRIPTING.md`, "Project tools");
        \\  call one with `call_project_tool`. The person approves each one's first use.
        \\- `.zigame/` — engine cache, the JSON Schema, logs, screenshots, and the reference files
        \\  this guide names. Git-ignored; never commit it.
        \\
        \\## Scene JSON
        \\
        \\```json
        \\{{
        \\  "zigame_scene": 1,
        \\  "entities": [
        \\    {{
        \\      "id": 3,
        \\      "name": "Ball",
        \\      "parent": null,
        \\      "components": {{
        \\        "Transform": {{ "position": [0, 1, 0], "rotation": [0, 0, 0, 1], "scale": [1, 1, 1] }},
        \\        "MeshRenderer": {{ "mesh": "sphere" }},
        \\        "Spinner": {{ "axis": [0, 1, 0], "degrees_per_second": 90 }}
        \\      }}
        \\    }}
        \\  ]
        \\}}
        \\```
        \\
        \\- `id` is a stable integer, unique in the file; `parent` is another entity's id or null.
        \\- Sibling order: a parent's `"children": [5, 3, 4]` or the file's `"roots": [2, 0, 1]`,
        \\  else the ids; a list naming a non-child fails to load. Use `reparent` with an `index`.
        \\- Component keys are the registered names; field keys are the field names. Omitted
        \\  fields keep their defaults; unknown keys are errors.
        \\- Values: numbers, booleans, strings; vectors are arrays (`[x, y, z]`, quaternions
        \\  `[x, y, z, w]`, colors `[r, g, b, a]` in 0..1); enums are the variant name as a string.
        \\- `MeshRenderer.mesh` is a primitive (`cube`, `sphere`, `plane`, `cylinder`, `cone`,
        \\  `torus`) or a glTF file under `assets/` (`assets/x.glb`, `assets/x.glb#Node` for one
        \\  node). `MeshRenderer.material` is a preset (`ground`, `blue`, `orange`, `red`, `green`,
        \\  `yellow`, `white`, `black`, `metal`, `gold`), `#rrggbb`, a PNG or JPEG under `assets/` used
        \\  as the base-colour texture, or a material file (`assets/materials/wood.json`); empty
        \\  keeps the glTF file's own materials.
        \\- `Environment`: the sky, its light and fog. `set_environment` with a `preset` (`noon`,
        \\  `sunset`, `night`) sets sky and sun; colours are linear. Indoors: `bounced_light`
        \\  `medium` and lamps. A glow smaller than about a computer screen (a strip, a bulb)
        \\  lights nothing: put a `Light` beside it, along a strip several. Screenshot after it.
        \\
        \\## Several scenes
        \\
        \\A bigger game is a persistent start scene (the player, the camera, `Screens`,
        \\`Variables`) with levels loaded UNDER it, one file each, listed in a `SubScenes`
        \\(`{{"scenes":[{{"path":"scenes/level1.json"}}]}}`); a door is a `SceneLoader` with
        \\`"mode": "swap"`. `list_scenes` says what is loaded. Each file keeps its own ids (a
        \\level's live ids are not its file ids); new roots
        \\go to the active scene (`set_active_scene`); an entity field cannot point into another
        \\scene. `create_scene`, `rename_scene` and `set_start_scene` manage the files.
        \\
        \\## Assets
        \\
        \\Bring a picture, model, sound, font or sky in with `import_asset` (a kit: `import_assets`),
        \\never by copying files: it checks the bytes, copies them to `assets/<kind>/` once by
        \\content, and with `at` or `onto` places it. An `.fbx`, `.obj` or compressed glTF
        \\becomes a `.glb`; re-import after a change. One checkpoint.
        \\
        \\- `list_assets`: every file, its kind and how many scenes and scripts use it.
        \\  `remove_file` deletes one nothing uses.
        \\- `assets/<file>.import.json`: that file's import settings, only the keys that differ
        \\  (`.zigame/schema/import-settings.schema.json`); `check` validates them.
        \\- `check_creature` shows a model's skin and coat faults in red. A `<model>.creature.json`
        \\  beside it declares intentional bare places and adds it to `check` (docs/ASSETS.md).
        \\- `assets/materials/<name>.json`: a `Material` in a file, worn by naming it in
        \\  `MeshRenderer.material`. `project.json` `fonts` names a TTF/OTF for `Label.font`.
        \\
        \\## Components
        \\
        \\`how_to` says which one does a job; **`get_schema` gives exact field names, types, ranges
        \\and defaults before you write one**: `components: ["FollowCamera", "Mover", "Text.color"]`,
        \\up to eight a call. Never read `.zigame/schema/` through the shell. The built-ins by
        \\category, described in its file in `{s}/`:
        \\
        \\
    , .{ default_scene, components_dir });

    for (component_categories, component_paths) |category, path| {
        try writer.print("- {s} (`{s}`):", .{ category, std.fs.path.basenamePosix(path) });
        var first = true;
        for (components.builtin_metas) |meta| {
            if (!std.mem.eql(u8, meta.category, category)) continue;
            // Bare: two quotes around each of a hundred names are read on
            // every turn and say nothing.
            try writer.print("{s} {s}", .{ if (first) "" else ",", meta.name });
            first = false;
        }
        try writer.writeAll(".\n");
    }

    // The tools' names left the guide on 2026-12-05 (F10): the server's tool
    // list hands every agent each name, description and schema, and the
    // recipes' doors teach the ones a feature needs.
    try writer.writeAll(
        \\
        \\The MCP tools come with the server's tool list. Resources: `zigame://scene` (the open
        \\world as scene JSON), `zigame://schema`, `zigame://logs`, `zigame://events` (the trace).
        \\
        \\## Verify your work — do not say "done" until you have
        \\
        \\**The recipe, in this order.** Every step is a tool, and each answers with
        \\NUMBERS you can quote back rather than a description you have to trust:
        \\
        \\```
        \\play_look {"moments":[{"input":"right:30","frames":40},{"input":"jump","frames":25}],"end":"paused"}
        \\events {"max":20}                      what actually happened, with frame numbers
        \\get_state {"entity":<id>}              where things ended up, plus a state digest
        \\probe_pixels {"y":0,"height":120}      is the picture right, by the numbers
        \\stop                                   the scene as it was
        \\```
        \\
        \\**`play_look` presses, plays and looks in one call**: a line and a picture for each moment.
        \\`"until":"score"` ends one when that happens, `"read":["Player.Transform.position"]` brings
        \\numbers. By hand it is `play`, `inject_input` (it lands on the NEXT stepped frame), `step`.
        \\Actions are `left`, `right`, `up`, `down`, `jump`, `fire`, `interact`, `pause`; a raw key is
        \\`"key:Space"` (its SDL name), a mouse button or a gamepad axis an `inject_input` object.
        \\
        \\**Write a test for anything that should keep working.** `tests/*.lua` are play
        \\tests: load a scene, press something, step, assert. `run_tests` runs them, and so
        \\does `check`. A failing test tells you the assertion, the frame it failed on and
        \\the last twenty events before it.
        \\
        \\```lua
        \\test("the player collects a coin", function(t)
        \\  t.load("scenes/main.json")
        \\  t.press("right", 0.5)          -- press an action for half a second and step it
        \\  t.press("jump")
        \\  t.step(120)                    -- two more seconds
        \\  t.expect_near(t.entity("Player").x, 4.2, 0.5)
        \\  t.expect_event("collision_begin", 60)
        \\end)
        \\```
        \\
        \\`how_to {"about": "t."}` lists the rest (`.zigame/TESTING.md` is the reference): `snapshot`
        \\to test from the middle of a game, `bench` when something feels slow (never guess), and a
        \\bug as a `.replay` file (`zigame run . --record bug.replay`) to reproduce before a fix.
        \\
        \\## Scripts (Lua 5.4)
        \\
        \\Behaviour is a plain Lua file under `scripts/`, attached with
        \\`"Script": { "path": "scripts/coin.lua", "enabled": true }`. Define any of
        \\`on_start(self)`, `on_update(self, dt)`, `on_destroy(self)`, `on_reload(self)` as globals.
        \\`self:get("Transform")` returns a component as a table and `self:set("Transform",
        \\{ position = {x=1,y=2,z=3} })` writes only the listed fields, for every component by
        \\name. `self:set_position(x, y)` moves one thing without a table; for many things moving
        \\every step, keep them in arrays and write them with one
        \\`zigame.world.set_many(ids, "Transform", "position", xs, ys)`. Also `self.state`,
        \\`zigame.after/every/emit/on`, `zigame.input.down/pressed/released/axis/rumble`.
        \\`zigame.physics.move/jump` drive a `CharacterBody` RELATIVE to what it stands on: a
        \\moving platform carries it, so never add the platform's motion yourself. Crouch
        \\it with `zigame.physics.crouch(id, true)`, not by its `height`.
        \\
        \\Scripts run only while playing; Stop restores the scene. Saving a script hot-reloads
        \\it: `on_start` does not run again, so keep setup in `self.state` or rebuild it in
        \\`on_reload`. The sandbox has no `io`/`os`/`require`; a failing script is skipped after its
        \\first error, and **`check` lists script errors with file and line**. **Ask `how_to` for a
        \\function** ("play a sound from a script") **or a family** ("zigame.physics"); the whole API
        \\is `.zigame/SCRIPTING.md`.
        \\
        \\## The loop — how to work here
        \\
        \\1. Read before you write: `list_entities` / `get_entities` for the current state,
        \\   `how_to` for what does the job, `get_schema` for field names. Never guess a name.
        \\2. Make the change with the tools: `spawn` / `set_component` / `remove_component` for one
        \\   or two, **`edit_entities` for many edits**, **`place` to add many** (props, widgets,
        \\   prefabs) in one call and one checkpoint, and **many similar things are ONE `Spawner`**,
        \\   never a `spawn` each; `aim` points a camera or a light. Never write `scenes/*.json` or
        \\   `ui/*.json` with a script; hand-edit a file only where no tool reaches.
        \\3. **After every visual change, call `screenshot` and look at the image** with your
        \\   image-capable file reader. Verify what is actually there, not what should be there.
        \\   Adjust and screenshot again until it is right.
        \\4. **Run `check` before saying you are done** and fix every error it reports (it
        \\   validates the project, its scenes and assets, script errors from the last play, **and
        \\   runs the play tests in `tests/`**). Anything that moves or reacts is verified first by
        \\   playing it: `play_look` (see "Verify your work").
        \\5. **Commit with `checkpoint`** when a step works: one-line summary, its best
        \\   screenshot as `picture`. Do it often: the user's Undo reverts it.
        \\
        \\## How changes persist
        \\
        \\- `spawn`, `set_component`, `remove_component` and `destroy` change only the **live
        \\  world**. Nothing is on disk until `save_scene` or `checkpoint` writes it.
        \\- While the game plays, your `set_component`, `remove_component` and `rename` also
        \\  reach the scene Stop restores, so they stay after Stop:
        \\  never stop the game to make a change stick (the turn's context says if it plays).
        \\- End a piece of work with `checkpoint` (saves the open scene, then commits);
        \\  `save_scene` alone only writes the file.
        \\- Never hand-edit a scene file and mutate it through the tools in the same step: the
        \\  engine hot-reloads the file and one of the two edits is lost. Pick one per step.
        \\
        \\`destroy` and overwriting scenes with `save_scene` are destructive: say what you are
        \\about to remove and why. Do not edit `.zigame/` or `.mcp.json`, nor this guide between
        \\its zigame:guide markers — the engine regenerates them. Notes of your own (or the
        \\person's) go above or below the markers and are kept.
        \\
    );
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("agent_files_tests.zig");
    _ = @import("agent_recipes.zig");
    // Every recipe run through the real tool handlers, and the regeneration
    // door through its tool: reached from here so the fast core tier runs
    // them and `-Dtest-filter=agent` finds them.
    _ = @import("../mcp/agent_recipes_tool_tests.zig");
}
