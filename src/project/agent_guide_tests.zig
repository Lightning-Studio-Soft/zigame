//! **The project teaches the agent**, through the doors a
//! project already has: `Project.create`, `Project.writeAgentFiles` and
//! `validateProject` (what `zigame check` runs). What an agent reads every
//! turn is the generated `AGENTS.md` / `.claude/CLAUDE.md`, so these tests read
//! THAT file and ask of it what an agent would trip over:
//!
//! - a recipe per feature (behaviours, screens, prefabs, publish), each with
//!   its doors, a worked example and how to verify it;
//! - no tool, field or word in backticks that the engine does not have (a
//!   renamed tool fails here), and no `zigame <command>` the CLI refuses;
//! - JSON that parses where it shows JSON;
//! - a size budget, because the file is read on every turn;
//! - a person's own notes around the generated block survive regeneration;
//! - `check` warns, once, when the guide is older than the engine — and says
//!   nothing when it is current.
//!
//! The finer rules (the stamp, the merge, each recipe's examples against the
//! registry and the tool schemas) are `agent_files_tests.zig` and
//! `agent_recipes_tests.zig`; `mcp/agent_recipes_tool_tests.zig` runs every
//! example through the real tool handlers.
const std = @import("std");
const project_mod = @import("project.zig");
const manifest_mod = @import("manifest.zig");
const validate = @import("validate.zig");
const components = @import("../components/mod.zig");
const ops_api = @import("../ops/api.zig");
const cli_args = @import("../cli/args.zig");
const agent_recipes = @import("agent_recipes.zig");
const offers = @import("offers.zig");
const agent_files = @import("agent_files.zig");
const harness_events = @import("../harness/events.zig");
const action_map = @import("../runtime/action_map.zig");
const templates = @import("templates.zig");
const moves_format = @import("../fighting/moves_format.zig");
const frame_data = @import("../fighting/frame_data.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;

const Project = project_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// Bytes the whole guide may take. The file is read on every turn, so growth
/// is a cost every conversation pays; raise this only with a reason in the
/// commit (docs/PROJECT_FORMAT.md → "The agent guide" records the size).
///
/// **And it must go in ONE Read** (finding F10 of the first-hour walk,
/// 2026-12-05): Claude Code refused the 47,868-byte guide twice, "File content
/// (16633 tokens) exceeds maximum allowed tokens (10000)". At that measured
/// 2.9 bytes a token, 17.1 KB is about 6,000 tokens, which leaves a person's own
/// notes around the block room before the limit (16 KB until the recipes
/// grew past it, a line each; the rest for the names of the components that
/// came after 1.0, and for stories, their recipe's line and the three kinds of
/// file). The component reference is
/// a file per drawer category (`componentFile`), read when one is needed.
pub const guide_budget_bytes: usize = 17 * 1024 + 128;

/// Bytes one topic file the guide points at may take: each must go in one
/// Read too, with room to spare.
pub const topic_budget_bytes: usize = 12 * 1024;

/// The file a drawer category's components are described in:
/// `.zigame/components/<category, lower case>.md`.
fn componentFile(buffer: []u8, category: []const u8) ![]const u8 {
    const prefix = ".zigame/components/";
    if (prefix.len + category.len + 3 > buffer.len) return error.NoSpaceLeft;
    @memcpy(buffer[0..prefix.len], prefix);
    for (category, buffer[prefix.len..][0..category.len]) |char, *out| out.* = std.ascii.toLower(char);
    @memcpy(buffer[prefix.len + category.len ..][0..3], ".md");
    return buffer[0 .. prefix.len + category.len + 3];
}

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}) };
        sandbox.len = try sandbox.tmp.dir.realPath(std.testing.io, &sandbox.buffer);
        return sandbox;
    }

    fn project(self: *const Sandbox, name: []const u8) !Project {
        const dir = try std.fs.path.join(allocator, &.{ self.buffer[0..self.len], name });
        defer allocator.free(dir);
        return Project.createWithOptions(allocator, dir, "empty", name, .{ .git = false });
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }
};

fn readGuide(project: *const Project, rel: []const u8) ![]u8 {
    return project.readFile(allocator, rel, 1 << 20);
}

/// Every recipe file the guide indexes (`.zigame/recipes/<key>.md`, written
/// beside it), one after another. Caller frees.
fn readRecipes(project: *const Project) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for (agent_recipes.paths) |path| {
        const text = try readGuide(project, path);
        defer allocator.free(text);
        try out.writer.writeAll(text);
        try out.writer.writeAll("\n");
    }
    return out.toOwnedSlice();
}

/// Everything the project teaches the agent: the guide, then the recipes it
/// indexes and the component files it names — what the name, command and
/// JSON scans hold to the engine.
fn readTaught(project: *const Project) ![]u8 {
    const guide = try readGuide(project, "AGENTS.md");
    defer allocator.free(guide);
    const recipes_text = try readRecipes(project);
    defer allocator.free(recipes_text);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll(guide);
    try out.writer.writeAll("\n");
    try out.writer.writeAll(recipes_text);
    for (agent_files.component_paths) |path| {
        const text = try readGuide(project, path);
        defer allocator.free(text);
        try out.writer.writeAll("\n");
        try out.writer.writeAll(text);
    }
    const moves = try readGuide(project, moves_format.format_path);
    defer allocator.free(moves);
    try out.writer.writeAll("\n");
    try out.writer.writeAll(moves);
    return out.toOwnedSlice();
}

/// The text of one `### ` section: from its heading to the next heading of
/// level three or less.
fn section(guide: []const u8, heading: []const u8) ?[]const u8 {
    const start = std.mem.indexOf(u8, guide, heading) orelse return null;
    var cursor = start + heading.len;
    while (std.mem.indexOfPos(u8, guide, cursor, "\n#")) |next| {
        const after = guide[next + 1 ..];
        if (std.mem.startsWith(u8, after, "# ") or std.mem.startsWith(u8, after, "## ") or std.mem.startsWith(u8, after, "### ")) {
            return guide[start..next];
        }
        cursor = next + 2;
    }
    return guide[start..];
}

test "the guide indexes every recipe, and the recipes file teaches each one" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Recipes");
    defer project.deinit();
    // The guide read on every turn says once where the files are, then names each.
    const index = try readGuide(&project, "AGENTS.md");
    defer allocator.free(index);
    for (&agent_recipes.all, agent_recipes.paths) |*recipe, path| {
        var line: [256]u8 = undefined;
        const wanted = try std.fmt.bufPrint(&line, "\n- **{s}**: {s}\n", .{ recipe.key, recipe.when });
        if (std.mem.indexOf(u8, index, wanted) == null) {
            std.debug.print("the guide's index does not list `{s}`\n", .{recipe.key});
            return error.RecipeNotIndexed;
        }
        // …and the file is there.
        try expect(project.exists(path));
    }
    const guide = try readRecipes(&project);
    defer allocator.free(guide);

    const features = [_][]const u8{ "# A real game", "# Behaviours", "# Screens", "# Prefabs", "# Publish" };
    for (features) |heading| {
        const text = section(guide, heading) orelse {
            std.debug.print("the guide has no recipe \"{s}\"\n", .{heading});
            return error.RecipeMissing;
        };
        // Every recipe says what drives it, shows it and says how to know it worked.
        for ([_][]const u8{ "**Doors**", "**Example**", "**Verify:**", "```" }) |part| {
            if (std.mem.indexOf(u8, text, part) == null) {
                std.debug.print("recipe \"{s}\" has no {s}\n", .{ heading, part });
                return error.RecipeIncomplete;
            }
        }
    }
    // The behaviours recipe carries the drawer's reaction vocabulary: every
    // action a row can take, and every event a row can wait for.
    const behaviours = section(guide, "# Behaviours").?;
    inline for (@typeInfo(components.reactions.Action).@"enum".field_names) |action| {
        if (std.mem.indexOf(u8, behaviours, "`" ++ action ++ "`") == null) {
            std.debug.print("the behaviours recipe does not say what `{s}` does\n", .{action});
            return error.ReactionActionMissing;
        }
    }
    inline for (@typeInfo(components.event_bus.Kind).@"enum".field_names) |kind| {
        if (std.mem.indexOf(u8, behaviours, kind) == null) return error.ReactionEventMissing;
    }
    // Each recipe lists the components of its drawer category.
    for (components.builtin_metas) |meta| {
        const heading: []const u8 = if (std.mem.eql(u8, meta.category, "Behaviour"))
            "# Behaviours"
        else if (std.mem.eql(u8, meta.category, "UI"))
            "# Screens"
        else if (std.mem.eql(u8, meta.category, "Prefab"))
            "# Prefabs"
        else
            continue;
        var quoted: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&quoted, "`{s}`", .{meta.name});
        if (std.mem.indexOf(u8, section(guide, heading).?, name) == null) {
            std.debug.print("recipe {s} does not list {s}\n", .{ heading, name });
            return error.ComponentMissing;
        }
    }
    // The publish recipe says the upload is the person's.
    try expect(std.mem.indexOf(u8, section(guide, "# Publish").?, "upload") != null);
}

/// Words in backticks that look like identifiers with an underscore and are
/// neither a tool, a component field, an enum value, a trace kind nor a
/// manifest key — and that the guide may still say. Keep this short: every
/// entry is a name the engine cannot check.
const known_words = [_][]const u8{
    // Lua callbacks a script defines.
    "on_start",
    "on_update",
    "on_destroy",
    "on_reload",
    // The scene file's own top-level key.
    "zigame_scene",
    // The custom events the engine emits by name (docs/PROJECT_FORMAT.md ->
    // "Reactions"): a level's flow and the last life gone.
    "level_started",
    "level_completed",
    "game_completed",
    "out_of_lives",
    // The join screen's (docs/PROJECT_FORMAT.md -> "The join screen").
    "players_joined",
    "join_cancelled",
    // The animation system's (docs/SCRIPTING.md -> "Animation"): a one-shot
    // clip's end and a state machine's event.
    "animation_finished",
    "animation_event",
    // A film's end (docs/STORY.md).
    "timeline_end",
    // A character's fall (docs/PHYSICS.md -> "A character that falls").
    "ragdoll_fell",
    "ragdoll_hit",
    "ragdoll_settled",
    "ragdoll_up",
};

/// Whether `schema` (a tool's JSON input schema) has a property called `name`.
fn schemaNames(schema: []const u8, name: []const u8) bool {
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, schema, search, name)) |at| : (search = at + name.len) {
        if (at == 0 or schema[at - 1] != '"') continue;
        const after = at + name.len;
        if (after + 1 < schema.len and schema[after] == '"' and schema[after + 1] == ':') return true;
    }
    return false;
}

fn isSnakeIdentifier(token: []const u8) bool {
    if (token.len < 3 or std.mem.indexOfScalar(u8, token, '_') == null) return false;
    if (token[0] == '_' or token[token.len - 1] == '_') return false;
    for (token) |char| {
        if (!(std.ascii.isLower(char) or std.ascii.isDigit(char) or char == '_')) return false;
    }
    return true;
}

fn isKnownWord(token: []const u8) bool {
    for (ops_api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, token)) return true;
        // A tool's own argument (`fit_height`, `paths`): a property its input
        // schema names, which the MCP server checks a call against.
        if (schemaNames(tool.input_schema, token)) return true;
    }
    for (known_words) |word| if (std.mem.eql(u8, word, token)) return true;
    // A key of a fighter's moves file, and a move's level.
    for (std.enums.values(moves_format.Object)) |object| if (object.has(token)) return true;
    if (std.meta.stringToEnum(frame_data.Level, token) != null) return true;
    inline for (@typeInfo(manifest_mod.Manifest).@"struct".field_names) |key| {
        if (std.mem.eql(u8, key, token)) return true;
    }
    inline for (@typeInfo(harness_events.Kind).@"enum".field_names) |kind| {
        if (std.mem.eql(u8, kind, token)) return true;
    }
    // An action of the built-in input map (`ui_back`, `jump`) and a
    // template's name (`platformer_game`): words a project is made of.
    for (action_map.defaults.table) |action| {
        if (std.mem.eql(u8, action.name, token)) return true;
    }
    // What makes an action count (`double_tap`).
    if (std.meta.stringToEnum(action_map.Trigger, token) != null) return true;
    for (templates.all) |template| {
        if (std.mem.eql(u8, template.name, token)) return true;
    }
    for (components.builtin_metas) |meta| {
        for (meta.fields) |field| {
            if (std.mem.eql(u8, field.name, token)) return true;
            for (field.enum_names) |name| if (std.mem.eql(u8, name, token)) return true;
        }
        for (meta.rows) |table| {
            if (std.mem.eql(u8, table.name, token)) return true;
            for (table.fields) |field| {
                if (std.mem.eql(u8, field.name, token)) return true;
                for (field.enum_names) |name| if (std.mem.eql(u8, name, token)) return true;
            }
        }
    }
    return false;
}

test "every tool-like name the guide shows is a tool, a field or a word the engine has" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Names");
    defer project.deinit();
    const guide = try readTaught(&project);
    defer allocator.free(guide);

    var unknown: usize = 0;
    var parts = std.mem.splitScalar(u8, guide, '`');
    var inside = false;
    while (parts.next()) |part| : (inside = !inside) {
        if (!inside) continue;
        if (!isSnakeIdentifier(part)) continue;
        if (isKnownWord(part)) continue;
        std.debug.print("the guide names `{s}`, which is no tool, field or word of this engine\n", .{part});
        unknown += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), unknown);
}

test "every zigame command the guide shows is one the command line parses" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Commands");
    defer project.deinit();
    const guide = try readTaught(&project);
    defer allocator.free(guide);

    var seen: usize = 0;
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, guide, search, "`zigame ")) |start| {
        const body_start = start + "`zigame ".len;
        const end = std.mem.indexOfScalarPos(u8, guide, body_start, '`') orelse break;
        search = end + 1;
        const command = guide[body_start..end];
        var argv: [24][]const u8 = undefined;
        var count: usize = 0;
        var words = std.mem.tokenizeScalar(u8, command, ' ');
        while (words.next()) |word| {
            if (count == argv.len) break;
            argv[count] = word;
            count += 1;
        }
        seen += 1;
        // A syntax line from the help (`<dir>`, `[--json]`) may not parse as
        // given; what it may never be is a command or an option the CLI does
        // not know.
        _ = cli_args.parse(argv[0..count]) catch |err| switch (err) {
            error.UnknownCommand => {
                std.debug.print("the guide shows `zigame {s}`, and there is no such command\n", .{command});
                return err;
            },
            else => {},
        };
    }
    try expect(seen > 0);
}

test "every JSON the guide shows parses, in a json block and after a tool name" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Json");
    defer project.deinit();
    const guide = try readTaught(&project);
    defer allocator.free(guide);

    // A format string's doubled brace written out by `writeAll` reads `{{`,
    // which no JSON has (an object opens with a key or closes at once).
    if (std.mem.indexOf(u8, guide, "{{")) |at| {
        std.debug.print("the guide shows a doubled brace: \"{s}\"\n", .{guide[at -| 40..@min(guide.len, at + 40)]});
        return error.DoubledBrace;
    }

    // Every call line in a plain ``` block: `tool {json}`. A fence opens
    // with ``` and an info string (json, lua, none) and closes with a bare ```.
    var calls: usize = 0;
    var fence: ?[]const u8 = null;
    var all_lines = std.mem.splitScalar(u8, guide, '\n');
    while (all_lines.next()) |raw| {
        if (std.mem.startsWith(u8, raw, "```")) {
            fence = if (fence == null) raw[3..] else null;
            continue;
        }
        const info = fence orelse continue;
        if (info.len != 0) continue;
        {
            const line = raw;
            const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            if (space + 1 >= line.len or line[space + 1] != '{') continue;
            var tool_known = false;
            for (ops_api.tools) |tool| {
                if (std.mem.eql(u8, tool.name, line[0..space])) tool_known = true;
            }
            if (!tool_known) continue;
            // The arguments run to the end of the JSON value: count braces.
            const args = line[space + 1 ..];
            var depth: usize = 0;
            var end: usize = 0;
            var in_string = false;
            for (args, 0..) |char, index| {
                if (char == '"' and (index == 0 or args[index - 1] != '\\')) in_string = !in_string;
                if (in_string) continue;
                if (char == '{') depth += 1;
                if (char == '}') {
                    depth -= 1;
                    if (depth == 0) {
                        end = index + 1;
                        break;
                    }
                }
            }
            const json = args[0..end];
            // `<id>` is the one placeholder the verify recipe uses.
            if (std.mem.indexOf(u8, json, "<") != null) continue;
            var parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch {
                std.debug.print("the guide's call `{s}` does not carry JSON: {s}\n", .{ line[0..space], json });
                return error.CallJsonInvalid;
            };
            parsed.deinit();
            calls += 1;
        }
    }
    try expect(calls >= 10);

    // And every ```json block.
    var json_blocks: usize = 0;
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, guide, search, "```json\n")) |start| {
        const body = start + "```json\n".len;
        const end = std.mem.indexOfPos(u8, guide, body, "```") orelse break;
        search = end + 3;
        const text = guide[body..end];
        // The prefab entry keeps `<an unused id>` in prose, never in a block.
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch {
            std.debug.print("a ```json block in the guide is not JSON:\n{s}\n", .{text});
            return error.JsonBlockInvalid;
        };
        parsed.deinit();
        json_blocks += 1;
    }
    try expect(json_blocks >= 2);
}

test "the guide stays inside its budget: it is read on every turn" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Budget");
    defer project.deinit();
    const guide = try readGuide(&project, "AGENTS.md");
    defer allocator.free(guide);
    if (guide.len > guide_budget_bytes) {
        std.debug.print("the agent guide is {d} bytes; its budget is {d}\n", .{ guide.len, guide_budget_bytes });
        return error.GuideOverBudget;
    }
}

test "the guide sends many similar things to one spawner, never a spawn each" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Many");
    defer project.deinit();
    const guide = try readGuide(&project, "AGENTS.md");
    defer allocator.free(guide);
    try expect(std.mem.indexOf(u8, guide, "many similar things are ONE `Spawner`**,\n   never a `spawn` each") != null);
}

test "the guide sends a question about zigame itself to how_to, and offers what the person lacks once, the answer kept where how_to reads it" {
    // Asked "can I sell my game", an agent answered from memory; asked for a
    // model of the person's own picture, it never said that Tripo makes one.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Questions");
    defer project.deinit();
    const guide = try readGuide(&project, "AGENTS.md");
    defer allocator.free(guide);
    for ([_][]const u8{
        "A question about zigame itself", "never to memory", "where to click", // a question
        "offered once", "what it costs", "goes on without it", // an offer
        "`" ++ offers.path ++ "`", "`" ++ offers.line ++ "`", // where the answer is kept, in the form `how_to` reads
    }) |needle| {
        if (std.mem.indexOf(u8, guide, needle) == null) {
            std.debug.print("the guide does not say \"{s}\"\n", .{needle});
            return error.OfferRuleMissing;
        }
    }
}

test "the guide says a saved script's on_start does not run again, and where its setup goes instead" {
    // Run 9 (round fixes11, stream r9bugs): a script hot-reloaded mid-play
    // lost the table its `on_start` had built, and the next frame failed.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Reload");
    defer project.deinit();
    const guide = try readGuide(&project, "AGENTS.md");
    defer allocator.free(guide);
    // As one line: the guide wraps its prose.
    std.mem.replaceScalar(u8, guide, '\n', ' ');
    try expect(std.mem.indexOf(u8, guide, "Saving a script hot-reloads it: `on_start` does not run again, so keep setup in `self.state` or rebuild it in `on_reload`.") != null);
}

test "every component is described in its drawer category's own file, each one Read takes, and the entry names every component and file but describes none" {
    // F10 (2026-12-05): 28.5 KB of the 47.9 KB guide was the component list,
    // so the entry an agent reads first could not be read in one call.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Topics");
    defer project.deinit();
    const entry = try readGuide(&project, "AGENTS.md");
    defer allocator.free(entry);
    for (components.builtin_metas) |meta| {
        var path_buffer: [96]u8 = undefined;
        const path = try componentFile(&path_buffer, meta.category);
        const text = readGuide(&project, path) catch |err| {
            std.debug.print("the components of category {s} have no file {s}: {s}\n", .{ meta.category, path, @errorName(err) });
            return err;
        };
        defer allocator.free(text);
        var line_buffer: [1024]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buffer, "- `{s}` — {s} Fields:", .{ meta.name, meta.description });
        if (std.mem.indexOf(u8, text, line) == null) {
            std.debug.print("{s} does not describe {s}\n", .{ path, meta.name });
            return error.ComponentNotDescribed;
        }
        if (text.len > topic_budget_bytes) {
            std.debug.print("{s} is {d} bytes; one topic file may take {d}\n", .{ path, text.len, topic_budget_bytes });
            return error.TopicOverBudget;
        }
        // The entry names the component and its file, and leaves the
        // description to the file.
        if (!namesWord(entry, meta.name)) {
            std.debug.print("the guide does not name the component {s}\n", .{meta.name});
            return error.ComponentNotNamed;
        }
        try expect(std.mem.indexOf(u8, entry, "`" ++ agent_files.components_dir ++ "/`:") != null);
        var file: [96]u8 = undefined;
        try expect(std.mem.indexOf(u8, entry, try std.fmt.bufPrint(&file, "(`{s}`):", .{std.fs.path.basenamePosix(path)})) != null);
        try expect(std.mem.indexOf(u8, entry, line) == null);
    }
    // A recipe about a category sends the agent to that category's file.
    for (&agent_recipes.all, agent_recipes.paths) |*recipe, recipe_path| {
        const category = recipe.category orelse continue;
        var path_buffer: [96]u8 = undefined;
        const text = try readGuide(&project, recipe_path);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, try componentFile(&path_buffer, category)) == null) {
            std.debug.print("recipe {s} does not name the file of its category {s}\n", .{ recipe.key, category });
            return error.CategoryFileNotNamed;
        }
    }
}

test "the guide sends a first idea to the first-look recipe and the full pass to the real-game recipe, for a terminal that never reads the editor's instructions" {
    // The editor's standing instructions (`.zigame/agent-system.md`) carry the
    // craft rules; an agent CLI started in the project's folder by hand (or
    // beside `zigame mcp`) reads only this guide.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Craft");
    defer project.deinit();
    const guide = try readGuide(&project, "AGENTS.md");
    defer allocator.free(guide);
    // A first idea gets a first look before any question;
    // the full pass, a level or a
    // big change follows the real-game recipe.
    const first_look = agent_recipes.find("first_look") orelse return error.FirstLookRecipeMissing;
    const recipe = agent_recipes.find("real_game") orelse return error.RecipeMissing;
    var first_buffer: [160]u8 = undefined;
    const first_lead = try std.fmt.bufPrint(&first_buffer, "A first idea for a game? Start with **{s}**", .{first_look.key});
    var buffer: [160]u8 = undefined;
    const lead = try std.fmt.bufPrint(&buffer, "The full art pass, a level or a big change? Start with **{s}**", .{recipe.key});
    const first_at = std.mem.indexOf(u8, guide, first_lead) orelse {
        std.debug.print("the guide does not say \"{s}\"\n", .{first_lead});
        return error.FirstLookLeadMissing;
    };
    const lead_at = std.mem.indexOf(u8, guide, lead) orelse {
        std.debug.print("the guide does not say \"{s}\"\n", .{lead});
        return error.CraftLeadMissing;
    };
    try expect(first_at < lead_at);
    // The old lead sent a first idea straight to the full pass's questions.
    try expect(std.mem.indexOf(u8, guide, "Asked for a game, a level or a big change?") == null);
}

test "the guide says an edit made while the game plays stays after Stop, so the game is never stopped to keep it" {
    // The clean-account live gate (2026-09-27): asked "make it blue" while the
    // game played, the agent stopped the person's game, believing "anything
    // changed during play is lost on Stop" — false since D31.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Playing");
    defer project.deinit();
    const guide = try readGuide(&project, "AGENTS.md");
    defer allocator.free(guide);
    try expect(std.mem.indexOf(u8, guide, "never stop the game to make a change stick") != null);
}

test "the guide and the recipes say a CharacterBody rides its platform by itself, so a script never adds the platform's motion" {
    // Run 4 (2026-10-14): the agent added the lift's motion to its fox's
    // `move` — nothing it read said the engine carries a character — and the
    // fox rode at twice the platform's speed (docs/PHYSICS.md -> "Moving
    // platforms").
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Lift");
    defer project.deinit();
    const guide = try readGuide(&project, "AGENTS.md");
    defer allocator.free(guide);
    try expect(std.mem.indexOf(u8, guide, "drive a `CharacterBody` RELATIVE to what it stands on") != null);
    try expect(std.mem.indexOf(u8, guide, "never add the platform's motion yourself") != null);
    const behaviours = try readGuide(&project, agent_recipes.pathFor("behaviours") orelse return error.RecipeMissing);
    defer allocator.free(behaviours);
    try expect(std.mem.indexOf(u8, behaviours, "A `CharacterBody` rides a `Mover` platform") != null);
}

test "an old project's single RECIPES.md is replaced by a file per recipe, and a recipe this engine no longer has is taken away" {
    // Fox run 5 (2026-10-18) read the old `.zigame/RECIPES.md` whole — about
    // 70k characters with the project — before its first build call. An old
    // project must not keep that file for an agent to find, nor a recipe file
    // an older engine wrote under a key that is gone.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Old");
    defer project.deinit();
    try project.writeFile(agent_recipes.legacy_file_path, "# Recipes: how each feature is built here\n\n### A real game, from a description\n\nThe old passes.\n");
    try project.writeFile(agent_recipes.dir_path ++ "/retired.md", "# A recipe an older engine had\n");
    // A person's file in that folder that is not a recipe file stays.
    try project.writeFile(agent_recipes.dir_path ++ "/notes.txt", "ours\n");

    try project.writeAgentFiles(4141);

    try expect(!project.exists(agent_recipes.legacy_file_path));
    try expect(!project.exists(agent_recipes.dir_path ++ "/retired.md"));
    try expect(project.exists(agent_recipes.dir_path ++ "/notes.txt"));
    for (&agent_recipes.all, agent_recipes.paths) |*recipe, path| {
        const text = try readGuide(&project, path);
        defer allocator.free(text);
        var heading: [128]u8 = undefined;
        try expect(std.mem.startsWith(u8, text, try std.fmt.bufPrint(&heading, "# {s}\n", .{recipe.title})));
    }
    // A fresh project never had the old file either.
    var fresh = try sandbox.project("Fresh");
    defer fresh.deinit();
    try expect(!fresh.exists(agent_recipes.legacy_file_path));
    try expect(fresh.exists(agent_recipes.pathFor("real_game").?));
}

test "a different MCP port leaves both guide files byte-identical: the guide points at the CLI's own MCP config, never the live port" {
    // A launch keeps the port `.mcp.json` names, and a busy one falls back to
    // a free one; the guide is committed with the project, so a port that
    // moves must not rewrite it (the checkpoints stream, 2026-12-05).
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Ports");
    defer project.deinit();

    try project.writeAgentFiles(4141);
    var before: [agent_files.guide_files.len][]u8 = undefined;
    for (agent_files.guide_files, &before) |rel, *slot| slot.* = try readGuide(&project, rel);
    defer for (before) |bytes| allocator.free(bytes);

    try project.writeAgentFiles(51800);
    for (agent_files.guide_files, before) |rel, old| {
        const after = try readGuide(&project, rel);
        defer allocator.free(after);
        std.testing.expectEqualStrings(old, after) catch |err| {
            std.debug.print("{s} changed when only the MCP port did\n", .{rel});
            return err;
        };
        try expect(std.mem.indexOf(u8, after, "127.0.0.1:") == null);
        // It says where the address is instead.
        try expect(std.mem.indexOf(u8, after, "`.mcp.json`") != null);
    }
    // The port went where the CLI reads it.
    const mcp = try readGuide(&project, ".mcp.json");
    defer allocator.free(mcp);
    try expect(std.mem.indexOf(u8, mcp, "127.0.0.1:51800/mcp") != null);
}

test "a person's own notes around the guide survive regeneration, in both guide files" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Notes");
    defer project.deinit();

    const generated = try readGuide(&project, "AGENTS.md");
    defer allocator.free(generated);
    const above = "# House rules\n\nThe jump stays short: never raise PlayerController.jump_height above 2.\n\n";
    const below = "\n## Notes from the person\n\nThe boss lives in scenes/boss.json; ask before touching it.\n";
    const with_notes = try std.mem.concat(allocator, u8, &.{ above, generated, below });
    defer allocator.free(with_notes);
    try project.writeFile("AGENTS.md", with_notes);
    try project.writeFile(".claude/CLAUDE.md", with_notes);

    try project.writeAgentFiles(4141);
    for ([_][]const u8{ "AGENTS.md", ".claude/CLAUDE.md" }) |rel| {
        const after = try readGuide(&project, rel);
        defer allocator.free(after);
        try expect(std.mem.startsWith(u8, after, above));
        try expect(std.mem.endsWith(u8, after, below));
        // …and the guide is in there once, not twice.
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, after, "— a zigame project"));
    }

    // A file that was never the engine's — a person's own AGENTS.md with no
    // guide in it — keeps every byte, and gains the guide.
    const own = "# Our team's agent notes\n\nUse British spelling in every caption.\n";
    try project.writeFile("AGENTS.md", own);
    try project.writeAgentFiles(4141);
    const merged = try readGuide(&project, "AGENTS.md");
    defer allocator.free(merged);
    try expect(std.mem.endsWith(u8, merged, own));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, merged, "— a zigame project"));
}

/// The diagnostics `check` gives about the guide files.
fn guideWarnings(project: *const Project, found: *[4]ops_api.Diagnostic) !usize {
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const diagnostics = try validate.validateProject(allocator, project, &registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    var count: usize = 0;
    for (diagnostics) |diagnostic| {
        const path = diagnostic.path orelse continue;
        if (!std.mem.eql(u8, path, "AGENTS.md") and !std.mem.eql(u8, path, ".claude/CLAUDE.md")) continue;
        if (count < found.len) {
            // Copy what the caller reads: the diagnostics are freed on return.
            found[count] = .{ .severity = diagnostic.severity, .message = "", .path = if (std.mem.eql(u8, path, "AGENTS.md")) "AGENTS.md" else ".claude/CLAUDE.md", .line = diagnostic.line };
            if (std.mem.indexOf(u8, diagnostic.message, "zigame agent-files") != null) found[count].message = "names the fix";
            if (std.mem.indexOf(u8, diagnostic.message, ".claude/CLAUDE.md is out of date too") != null) found[count].message = "names the fix and the other file";
            if (std.mem.indexOf(u8, diagnostic.message, "engine 0.0.1") != null and found[count].message.len != 0) found[count].message = "names the fix and the old engine";
        }
        count += 1;
    }
    return count;
}

test "check warns once when the guide is older than the engine, and not when it is current" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Stale");
    defer project.deinit();
    var found: [4]ops_api.Diagnostic = undefined;

    // Fresh from `create`: nothing to say.
    try std.testing.expectEqual(@as(usize, 0), try guideWarnings(&project, &found));

    // A guide from an engine that did not stamp it (the whole file generated,
    // under the old "edits are overwritten" line), in both files: ONE warning,
    // on AGENTS.md at that line, naming the other file and the fix.
    const legacy = "# Stale — a zigame project\n\n<!-- generated by zigame; edits are overwritten on open -->\n\nThe old guide.\n";
    try project.writeFile("AGENTS.md", legacy);
    try project.writeFile(".claude/CLAUDE.md", legacy);
    try std.testing.expectEqual(@as(usize, 1), try guideWarnings(&project, &found));
    try std.testing.expectEqual(ops_api.Severity.warn, found[0].severity);
    try std.testing.expectEqualStrings("AGENTS.md", found[0].path.?);
    try std.testing.expectEqual(@as(?u32, 3), found[0].line);
    try std.testing.expectEqualStrings("names the fix and the other file", found[0].message);

    // A stamped guide from an older engine, in one file only.
    try project.writeAgentFiles(4141);
    const old = "<!-- zigame:guide engine=0.0.1 digest=0000000000000000 | generated -->\n# Stale — a zigame project\n<!-- /zigame:guide -->\n";
    try project.writeFile(".claude/CLAUDE.md", old);
    try std.testing.expectEqual(@as(usize, 1), try guideWarnings(&project, &found));
    try std.testing.expectEqualStrings(".claude/CLAUDE.md", found[0].path.?);
    try std.testing.expectEqual(@as(?u32, 1), found[0].line);
    try std.testing.expectEqualStrings("names the fix and the old engine", found[0].message);

    // Regenerated: current again, and `check` is quiet.
    try project.writeAgentFiles(4141);
    try std.testing.expectEqual(@as(usize, 0), try guideWarnings(&project, &found));
}

test "a project has the moves file's whole format and the files that show it, each in one Read" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try sandbox.project("Fight");
    defer project.deinit();
    const format_text = readGuide(&project, moves_format.format_path) catch |err| {
        std.debug.print("a new project has no {s}: {s}\n", .{ moves_format.format_path, @errorName(err) });
        return err;
    };
    defer allocator.free(format_text);
    // Every key the parser reads is in it (`moves_format_tests.zig` holds the
    // list to the parser, both ways).
    for (std.enums.values(moves_format.Object)) |object| {
        for (object.keys()) |key| {
            var quoted: [64]u8 = undefined;
            try expect(std.mem.indexOf(u8, format_text, try std.fmt.bufPrint(&quoted, "`{s}`", .{key.name})) != null);
        }
    }
    try expect(format_text.len <= topic_budget_bytes);
    for (moves_format.examples) |example| {
        const text = try readGuide(&project, example.path);
        defer allocator.free(text);
        try std.testing.expectEqualStrings(example.text, text);
        try expect(text.len <= topic_budget_bytes);
    }
    // Its components lead there too: `get_schema` and the drawer say the same words.
    const described = try readGuide(&project, agent_files.componentsPathFor("Fighting").?);
    defer allocator.free(described);
    try expect(std.mem.indexOf(u8, described, moves_format.format_path) != null);
    try expect(std.mem.indexOf(u8, described, "docs/FIGHTING.md") == null);
}

test "the Lua reference a project has names all of zigame.fight: every function, every field of what it answers, every key it takes" {
    const reference = agent_files.scripting_reference;
    const start = std.mem.indexOf(u8, reference, "\n## Fighting\n") orelse {
        std.debug.print("the scripting reference has no section on fighting\n", .{});
        return error.SectionMissing;
    };
    const end = std.mem.indexOfPos(u8, reference, start + 4, "\n## ") orelse reference.len;
    const text = reference[start..end];
    const bindings = @embedFile("../scripting/bindings.zig");

    // `setFn(lua, "state", luaFightState);` registers a function.
    var functions: usize = 0;
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, bindings, search, ", luaFight")) |at| : (search = at + 1) {
        const name_end = at - 1;
        const name_start = std.mem.lastIndexOfScalar(u8, bindings[0..name_end], '"').? + 1;
        var buffer: [96]u8 = undefined;
        const call = try std.fmt.bufPrint(&buffer, "`zigame.fight.{s}(", .{bindings[name_start..name_end]});
        if (std.mem.indexOf(u8, text, call) == null) {
            std.debug.print("the fighting section does not describe {s}...)`\n", .{call[1..]});
            return error.FunctionMissing;
        }
        functions += 1;
    }
    try std.testing.expectEqual(@as(usize, 5), functions);
    // And nothing it names is made up.
    search = 0;
    while (std.mem.indexOfPos(u8, text, search, "zigame.fight.")) |at| : (search = at + 1) {
        const name = std.mem.sliceTo(text[at + "zigame.fight.".len ..], '(');
        if (std.mem.startsWith(u8, name, "*")) continue;
        var buffer: [96]u8 = undefined;
        if (std.mem.indexOf(u8, bindings, try std.fmt.bufPrint(&buffer, "setFn(lua, \"{s}\", luaFight", .{name})) == null) {
            std.debug.print("the fighting section names zigame.fight.{s}, which is not there\n", .{name});
            return error.FunctionUnknown;
        }
    }

    // The fields each puts in its answer, and the keys `set_input` reads.
    const part_start = std.mem.indexOf(u8, bindings, "pub fn pushFightEventPayload(").?;
    const part_end = std.mem.indexOfPos(u8, bindings, part_start, "fn luaCamera").?;
    var fields: usize = 0;
    for ([_][]const u8{ "setField(-2, \"", "(lua, abs, \"" }) |before| {
        var cursor = part_start;
        while (std.mem.indexOfPos(u8, bindings[0..part_end], cursor, before)) |at| {
            const name = std.mem.sliceTo(bindings[at + before.len ..], '"');
            cursor = at + before.len;
            // `source`, `other` and `value` are the shape every event has
            // ("Events"), under the fight's own names here.
            if (std.mem.eql(u8, name, "source") or std.mem.eql(u8, name, "other") or std.mem.eql(u8, name, "value")) continue;
            if (!namesWord(text, name)) {
                std.debug.print("the fighting section does not name the field \"{s}\"\n", .{name});
                return error.FieldMissing;
            }
            fields += 1;
        }
    }
    try expect(fields >= 50);
}

/// Whether `word` is in `text` on its own, not inside a longer name.
fn namesWord(text: []const u8, word: []const u8) bool {
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, text, search, word)) |at| : (search = at + 1) {
        const before = if (at == 0) ' ' else text[at - 1];
        const after = if (at + word.len == text.len) ' ' else text[at + word.len];
        if (before != '_' and !std.ascii.isAlphanumeric(before) and after != '_' and !std.ascii.isAlphanumeric(after)) return true;
    }
    return false;
}
