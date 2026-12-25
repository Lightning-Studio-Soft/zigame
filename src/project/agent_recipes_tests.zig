//! Every name and every example in the guide's recipes, checked against the
//! engine that prints them (`agent_recipes.zig`). A renamed tool, a removed
//! CLI action, a renamed field or a JSON shape a tool no longer takes fails
//! here, in the fast core tier, before an agent ever reads the guide.
//! `mcp/agent_recipes_tool_tests.zig` then RUNS every example on a fresh
//! project through the real tool handlers.
const std = @import("std");
const recipes = @import("agent_recipes.zig");
const art_styles = @import("art_styles.zig");
const agent_files = @import("agent_files.zig");
const manifest_mod = @import("manifest.zig");
const offers = @import("offers.zig");
const ops_api = @import("../ops/api.zig");
const cli_args = @import("../cli/args.zig");
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const serialization = @import("../scene/serialization.zig");
const world_mod = @import("../ecs/world.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const harness_events = @import("../harness/events.zig");
const action_map = @import("../runtime/action_map.zig");
const publish_settings = @import("publish_settings.zig");
const moves_format = @import("../fighting/moves_format.zig");
const states_machine = @import("../animation/states_machine.zig");
const frame_data = @import("../fighting/frame_data.zig");
const quest_file = @import("../story/quest_file.zig");
const story_json = @import("../story/story_json.zig");
const talk_file = @import("../story/talk_file.zig");
const timeline_file = @import("../story/timeline_file.zig");
const import_settings = @import("../assets/import_settings.zig");
const agent_api = @import("../agent/api.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// The most any one recipe's own budget (`Recipe.budget`) may be. Since
/// 2026-10-18 each recipe is a file of its own (`.zigame/recipes/<key>.md`)
/// that the agent reads when a step needs it, so there is no total any more:
/// fox run 5 read the old single `.zigame/RECIPES.md` whole — 40.9 KB of its
/// 40,960 — before its first build call. A file is read in full, so this
/// ceiling is what one read may cost.
pub const recipe_budget_ceiling_bytes: usize = 8 * 1024;

fn isForbidden(name: []const u8) bool {
    for (ops_api.forbidden_tool_names) |forbidden| {
        if (std.mem.eql(u8, forbidden, name)) return true;
    }
    return false;
}

fn render(recipe: *const recipes.Recipe) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try recipes.writeRecipe(&out.writer, recipe);
    return out.toOwnedSlice();
}

test "the guide has a recipe for each feature the roadmap names, in order" {
    // `first_look` first: a first idea becomes a playable first version from
    // the engine's own pieces, then one question.
    // `real_game` next: the full pass, the process every other recipe is a
    // step of (docs/GAME_QUALITY.md, the 2026-10-10 baseline's shortfall 9).
    // `finished_game` third: what a game played through is made of.
    // `art_style` last: the look a person picks by name.
    const keys = [_][]const u8{ "first_look", "real_game", "finished_game", "behaviours", "screens", "prefabs", "animation", "characters", "procgen", "landscape", "weather", "crowds", "navigation", "native", "publish", "upgrade", "art", "tripo", "sound", "stylized", "netcode", "fighting", "story", "art_style" };
    // Lengths first: a missing recipe fails here at run time, not as a compile error.
    try std.testing.expectEqual(keys.len, recipes.all.len);
    for (keys, 0..) |key, index| {
        const recipe = recipes.all[index];
        try std.testing.expectEqualStrings(key, recipe.key);
        try expect(recipe.example.len > 0);
        try expect(recipe.verify.len > 0);
        try expect(recipe.tools.len > 0);
    }
}

test "every tool a recipe names is one of this engine's tools, and none is the person's alone" {
    for (recipes.all) |recipe| {
        for (recipe.tools) |name| {
            if (recipes.findTool(name) == null) {
                std.debug.print("recipe {s} lists `{s}`, which is not in api.tools\n", .{ recipe.key, name });
                return error.UnknownTool;
            }
            try expect(!isForbidden(name));
        }
        for ([_][]const recipes.Step{ recipe.example, recipe.verify }) |steps| {
            for (steps) |step| {
                if (recipes.findTool(step.tool) == null) {
                    std.debug.print("recipe {s} calls `{s}`, which is not in api.tools\n", .{ recipe.key, step.tool });
                    return error.UnknownTool;
                }
                try expect(!isForbidden(step.tool));
            }
        }
    }
}

/// The subset of JSON Schema the tool table uses: `required`, `properties`
/// (with `enum` on a property) and `additionalProperties: false`.
fn checkAgainstSchema(recipe: []const u8, step: recipes.Step, args: std.json.ObjectMap) !void {
    // `orelse`, not `.?`: a renamed tool must fail this test, not crash the binary.
    const tool = recipes.findTool(step.tool) orelse return error.UnknownTool;
    var schema = try std.json.parseFromSlice(std.json.Value, allocator, tool.input_schema, .{});
    defer schema.deinit();
    const root = schema.value.object;
    if (root.get("required")) |required| {
        for (required.array.items) |key| {
            if (args.get(key.string) == null) {
                std.debug.print("recipe {s}: `{s}` needs \"{s}\"\n", .{ recipe, step.tool, key.string });
                return error.RequiredArgumentMissing;
            }
        }
    }
    const properties = if (root.get("properties")) |value| value.object else return;
    var keys = args.iterator();
    while (keys.next()) |entry| {
        const property = properties.get(entry.key_ptr.*) orelse {
            std.debug.print("recipe {s}: `{s}` takes no \"{s}\"\n", .{ recipe, step.tool, entry.key_ptr.* });
            return error.UnknownArgument;
        };
        if (property != .object) continue;
        const allowed = property.object.get("enum") orelse continue;
        const given = entry.value_ptr.*;
        if (given != .string) continue;
        var ok = false;
        for (allowed.array.items) |choice| {
            if (choice == .string and std.mem.eql(u8, choice.string, given.string)) ok = true;
        }
        if (!ok) {
            std.debug.print("recipe {s}: `{s}` \"{s}\" is not one of its values\n", .{ recipe, step.tool, entry.key_ptr.* });
            return error.ArgumentNotInEnum;
        }
    }
}

/// A component's fields, as a tool would apply them: onto the defaults,
/// through the registry — the same check `set_component` makes.
fn checkComponent(registry: *const ComponentRegistry, recipe: []const u8, name: []const u8, fields: std.json.Value) !void {
    const meta = registry.getMetaByName(name) orelse {
        // A component the recipe's own native code declares: its tool test builds it.
        if (declaredInNativeCode(recipe, name)) return;
        std.debug.print("recipe {s} names a component `{s}` that is not registered\n", .{ recipe, name });
        return error.UnknownComponent;
    };
    const bytes = try allocator.alignedAlloc(u8, .fromByteUnits(component_meta.max_component_alignment), meta.size);
    defer allocator.free(bytes);
    if (meta.default_bytes) |defaults| @memcpy(bytes, defaults) else @memset(bytes, 0);
    var diag = serialization.Diag{};
    serialization.applyComponentJsonDiag(meta, bytes.ptr, fields, &diag) catch |err| {
        std.debug.print("recipe {s}: {s} does not take {f}: {s}\n", .{ recipe, name, std.json.fmt(fields, .{}), diag.message() });
        return err;
    };
}

/// Whether recipe `key`'s own Zig (a `.zig` file it writes) declares the
/// component `name`.
fn declaredInNativeCode(key: []const u8, name: []const u8) bool {
    const recipe = recipes.find(key) orelse return false;
    var buffer: [128]u8 = undefined;
    const needle = std.fmt.bufPrint(&buffer, ".name = \"{s}\"", .{name}) catch return false;
    for (recipe.files) |file| {
        if (std.mem.endsWith(u8, file.path, ".zig") and std.mem.indexOf(u8, file.text, needle) != null) return true;
    }
    return false;
}

test "every example's arguments are what its tool takes, and every component in them is what the registry takes" {
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const actions = action_map.builtin();

    var checked: usize = 0;
    for (recipes.all) |recipe| {
        for ([_][]const recipes.Step{ recipe.example, recipe.verify }) |steps| {
            for (steps) |step| {
                var parsed = try std.json.parseFromSlice(std.json.Value, allocator, if (step.args.len == 0) "{}" else step.args, .{});
                defer parsed.deinit();
                try expect(parsed.value == .object);
                const args = parsed.value.object;
                try checkAgainstSchema(recipe.key, step, args);

                if (std.mem.eql(u8, step.tool, "set_component")) {
                    try checkComponent(&registry, recipe.key, args.get("component").?.string, args.get("fields").?);
                }
                if (std.mem.eql(u8, step.tool, "spawn")) {
                    if (args.get("components")) |object| {
                        var entries = object.object.iterator();
                        while (entries.next()) |entry| try checkComponent(&registry, recipe.key, entry.key_ptr.*, entry.value_ptr.*);
                    }
                }
                // `set_environment`'s fields are the two components'.
                if (std.mem.eql(u8, step.tool, "set_environment")) {
                    if (args.get("environment")) |fields| try checkComponent(&registry, recipe.key, "Environment", fields);
                    if (args.get("weather")) |fields| try checkComponent(&registry, recipe.key, "Weather", fields);
                }
                if (std.mem.eql(u8, step.tool, "events")) {
                    if (args.get("kind")) |kind| try expect(harness_events.Kind.parse(kind.string) != null);
                }
                if (std.mem.eql(u8, step.tool, "inject_input")) {
                    const kind = if (args.get("kind")) |value| value.string else "action";
                    if (std.mem.eql(u8, kind, "action")) {
                        const name = args.get("name").?.string;
                        if (actions.find(name) == null) {
                            std.debug.print("recipe {s} injects the action \"{s}\", which the default input map does not have\n", .{ recipe.key, name });
                            return error.UnknownAction;
                        }
                    }
                }
                if (std.mem.eql(u8, step.tool, "play_look")) try checkMoments(&actions, recipe.key, args.get("moments").?);
                checked += 1;
            }
        }
    }
    try expect(checked >= 20);
}

/// Every input word of a `play_look` step is one the tool reads, and its action is in the
/// default input map.
fn checkMoments(actions: *const action_map.ActionMap, key: []const u8, moments: std.json.Value) !void {
    for (moments.array.items) |moment| {
        const input = moment.object.get("input") orelse continue;
        const words: []const std.json.Value = if (input == .array) input.array.items else &.{input};
        for (words) |word| {
            const injected = ops_api.parseInputWord(word.string) orelse {
                std.debug.print("recipe {s} presses \"{s}\", which is not an input\n", .{ key, word.string });
                return error.NotAnInput;
            };
            if (injected.kind != .action or actions.find(injected.name) != null) continue;
            std.debug.print("recipe {s} presses the action \"{s}\", which the default input map does not have\n", .{ key, injected.name });
            return error.UnknownAction;
        }
    }
}

/// Steps that press, play or look one at a time where `play_look` does it in one call.
fn looksOneByOne(steps: []const recipes.Step) bool {
    for (steps, 0..) |step, index| {
        if (!std.mem.eql(u8, step.tool, "step")) continue;
        for (steps[index + 1 ..]) |later| {
            if (std.mem.eql(u8, later.tool, "stop")) break;
            if (std.mem.eql(u8, later.tool, "screenshot")) return true;
        }
    }
    return false;
}

test "a recipe that plays and then looks does it in one play_look, never a step and a screenshot each" {
    var taught: usize = 0;
    for (recipes.all) |recipe| {
        for ([_][]const recipes.Step{ recipe.example, recipe.verify }) |steps| {
            if (looksOneByOne(steps)) {
                std.debug.print("recipe {s} plays with `step` and looks with `screenshot`: one `play_look` does both\n", .{recipe.key});
                return error.OneByOne;
            }
            for (steps) |step| taught += @intFromBool(std.mem.eql(u8, step.tool, "play_look"));
        }
    }
    try expect(taught >= 6);
}

test "the real-game recipe says which parts go to lanes once the look is approved, what waits for the main copy, and when not to" {
    const text = try render(recipes.find("real_game") orelse return error.RecipeMissing);
    defer allocator.free(text);
    const at = std.mem.indexOf(u8, text, "**Side by side**") orelse return error.NoLanes;
    const paragraph = text[at .. std.mem.indexOfPos(u8, text, at, "\n\n") orelse text.len];
    for ([_][]const u8{
        "after the yes to the look", "`checkpoint`", // the look is the person's; a lane starts from a checkpoint
        "tell the person what runs where", "at once", //
        "the layout (4)", "scenery and props (5", "sound and music (7)", "menus and screens (9)", // the parts
        "`merge_lane`", "when it is done", // each comes back by itself
        "light and feel on the main copy", // what needs the whole game waits
        "Not for a small game", "short of memory", // when not to
    }) |needle| {
        if (std.mem.indexOf(u8, paragraph, needle) != null) continue;
        std.debug.print("the real-game recipe's lanes do not say \"{s}\":\n{s}\n", .{ needle, paragraph });
        return error.LanesMissing;
    }
    // The numbers are the passes' own.
    for ([_][]const u8{ "\n4. **Greybox**", "\n5. **Dress**", "\n7. **Score**", "\n9. **The loop**" }) |pass| try expect(std.mem.indexOf(u8, text, pass) != null);
}

test "every file an example writes loads as what its path says: a scene through the registry, a fighter or a state machine through its parser" {
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var files: usize = 0;
    for (recipes.all) |recipe| {
        for (recipe.files) |file| {
            // A script runs in the recipe's own test (`mcp/agent_recipes_tool_tests.zig`).
            if (std.mem.endsWith(u8, file.path, ".lua")) continue;
            // So does native code: the native recipe's test builds it with the pinned Zig.
            if (std.mem.endsWith(u8, file.path, ".zig")) continue;
            if (std.mem.endsWith(u8, file.path, ".moves.json")) {
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                var problem: frame_data.Diagnostic = .{};
                _ = frame_data.parse(arena.allocator(), file.text, &problem) catch |err| {
                    std.debug.print("recipe {s}: {s}: {s}: {s}\n", .{ recipe.key, file.path, problem.pathText(), problem.messageText() });
                    return err;
                };
                files += 1;
                continue;
            }
            if (std.mem.endsWith(u8, file.path, ".states.json")) {
                var machine: states_machine.Machine = .{};
                var diag: states_machine.Diag = .{};
                states_machine.parse(allocator, file.text, &machine, &diag) catch |err| {
                    std.debug.print("recipe {s}: {s} does not load: {s}\n", .{ recipe.key, file.path, diag.message() });
                    return err;
                };
                try expect(machine.stateList().len > 0);
                files += 1;
                continue;
            }
            if (try readsAsStory(recipe.key, file.path, file.text)) {
                files += 1;
                continue;
            }
            var world = world_mod.World.init(allocator);
            defer world.deinit();
            var diag = serialization.Diag{};
            serialization.worldFromJsonDiag(allocator, &world, &registry, file.text, &diag) catch |err| {
                std.debug.print("recipe {s}: {s} does not load: {s}\n", .{ recipe.key, file.path, diag.message() });
                return err;
            };
            try expect(world.entityCount() > 0);
            files += 1;
        }
    }
    try expect(files >= 1);
}

/// Whether `path` is a story file's; that it doesn't read is an error.
fn readsAsStory(key: []const u8, path: []const u8, text: []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    inline for (.{ .{ ".talk.json", talk_file }, .{ ".quest.json", quest_file }, .{ ".timeline.json", timeline_file } }) |kind| {
        if (std.mem.endsWith(u8, path, kind[0])) {
            var diag: story_json.Diag = .{};
            _ = kind[1].parse(arena.allocator(), text, &diag) catch |err| {
                std.debug.print("recipe {s}: {s} does not read: {s}\n", .{ key, path, diag.message() });
                return err;
            };
            return true;
        }
    }
    return false;
}

test "every command line a recipe shows parses as the zigame command line" {
    for (recipes.all) |recipe| {
        for (recipe.commands) |command| {
            try expect(std.mem.startsWith(u8, command, "zigame "));
            var argv: [16][]const u8 = undefined;
            var count: usize = 0;
            var words = std.mem.tokenizeScalar(u8, command["zigame ".len..], ' ');
            while (words.next()) |word| : (count += 1) argv[count] = word;
            _ = cli_args.parse(argv[0..count]) catch |err| {
                std.debug.print("recipe {s} shows `{s}`, which the CLI refuses: {s}\n", .{ recipe.key, command, @errorName(err) });
                return err;
            };
        }
    }
}

test "a recipe's doors say each tool's own first sentence, its command line, and which ones ask the person" {
    const prefabs = try render(recipes.find("prefabs").?);
    defer allocator.free(prefabs);
    // The CLI door comes from `zigame --help`'s own table.
    try expect(std.mem.indexOf(u8, prefabs, "CLI: `zigame prefab <dir> make <id> [--out prefabs/<name>.json]`") != null);
    // A project edit no longer asks; `publish`, below, still does.
    try expect(std.mem.indexOf(u8, prefabs, "- `apply_prefab`: Write an instance back into its prefab file") != null);
    try expect(std.mem.indexOf(u8, prefabs, "category Prefab") != null);
    try expect(std.mem.indexOf(u8, prefabs, "`Prefab`") != null);

    const publish = try render(recipes.find("publish").?);
    defer allocator.free(publish);
    try expect(std.mem.indexOf(u8, publish, "- `publish` (asks the person)") != null);
    // Every target, with the words the /publish sheet and itch.io use.
    for (std.enums.values(publish_settings.Target)) |target| {
        var buffer: [96]u8 = undefined;
        const line = try std.fmt.bufPrint(&buffer, "`{s}` ({s}, itch.io channel `{s}`)", .{ target.text(), target.label(), target.defaultChannel() });
        try expect(std.mem.indexOf(u8, publish, line) != null);
    }
    // A tool with no command line (live session state) gets none.
    try expect(recipes.cliSyntaxFor("show_screen") == null);
}

test "the behaviours recipe carries the drawer's reaction table: every action with what its target and value hold" {
    const text = try render(recipes.find("behaviours").?);
    defer allocator.free(text);
    for (std.enums.values(components.reactions.Action)) |action| {
        var buffer: [64]u8 = undefined;
        const row = try std.fmt.bufPrint(&buffer, "| `{s}` | ", .{@tagName(action)});
        if (std.mem.indexOf(u8, text, row) == null) {
            std.debug.print("the reaction table has no row for {s}\n", .{@tagName(action)});
            return error.ReactionRowMissing;
        }
    }
    // The drawer's own words: the value label, the target placeholder.
    try expect(std.mem.indexOf(u8, text, "| `add_to_variable` | variable: `coins` | number: Amount |") != null);
    try expect(std.mem.indexOf(u8, text, "| `load_scene` | scene: `scenes/win.json` | text: Mode, replace (or additive, unload, swap) |") != null);
    try expect(std.mem.indexOf(u8, text, "| `destroy` | entity: `(this entity)` | none |") != null);
    // The `on` column lists every event a row can wait for, from its dropdown.
    try expect(std.mem.indexOf(u8, text, "- `on`: enter, exit, stay, hit, timer, death, collect, variable, custom") != null);
    try expect(std.mem.indexOf(u8, text, components.reactions.rows_descriptor.tooltip) != null);
}

/// The bar's items in a rendered recipe: each from a line opening with a
/// checkbox to the next such line or a blank line (an item wraps).
fn barLines(text: []const u8, found: *[16][]const u8) usize {
    const box = "\n- [ ] ";
    var count: usize = 0;
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, text, cursor, box)) |start| {
        const body = start + 1;
        const next_box = std.mem.indexOfPos(u8, text, body, box) orelse text.len;
        const blank = std.mem.indexOfPos(u8, text, body, "\n\n") orelse text.len;
        const end = @min(next_box, blank);
        if (count == found.len) break;
        found[count] = text[body..end];
        count += 1;
        cursor = end;
    }
    return count;
}

test "the real-game recipe asks the person first, teaches the passes in order and the bar line by line, each with its evidence" {
    // The 2026-10-10 baseline's shortfall 9 (docs/GAME_QUALITY.md): nothing told
    // zigame's agent to plan an art direction, dress and light a scene, score
    // it, tune its feel or playtest it — and nothing held it to a bar. And the person directs the build; the agent never assumes.
    const recipe = recipes.find("real_game") orelse return error.RecipeMissing;
    const text = try render(recipe);
    defer allocator.free(text);

    var cursor: usize = 0;
    // The Look comes before the Greybox (fox run 5, 2026-10-18: asked for cel
    // anime, it scored 24 sounds and laid out a primitive greybox before it made
    // one model, and it was stopped at that greybox).
    for ([_][]const u8{ "**Ask**", "**Design**", "**Look**", "**Greybox**", "**Dress**", "**Light**", "**Score**", "**Feel**", "**The loop**", "**After every pass**" }) |pass| {
        const at = std.mem.indexOfPos(u8, text, cursor, pass) orelse {
            std.debug.print("the real-game recipe has no pass {s} after byte {d}\n", .{ pass, cursor });
            return error.PassMissing;
        };
        cursor = at + pass.len;
    }
    // Plain files the person reads too: the design, and where each asset came from.
    try expect(std.mem.indexOf(u8, text, "`DESIGN.md`") != null);
    try expect(std.mem.indexOf(u8, text, "`CREDITS.md`") != null);

    // The journey: what it asks before building, how, and what it decides itself.
    for ([_][]const u8{
        "`ask_person`", "recommend", // a few questions, the one it recommends first
        "one level or several", "`set_art_style`", // scope, the look applied
        "made for this game", "CC0 kit", "a mix", "`make_sound`", "`make_music`", // assets
        "music", "camera and controls", // feel
        "\"Decisions\"", "Never assume", "\"just build it\"", // kept, never assumed, obeyed
        "**Ask** first, before reading the project", "four questions a card", // fox run 5 read ~70k characters first
    }) |needle| {
        if (std.mem.indexOf(u8, text, needle) == null) {
            std.debug.print("the real-game recipe does not say \"{s}\"\n", .{needle});
            return error.JourneyMissing;
        }
    }
    // The interview offers every art style the engine has, by the name a person sees: a new style
    // the question never names is a look nobody is asked about.
    for (art_styles.looks) |style_look| {
        if (std.ascii.findIgnoreCase(text, style_look.label) == null) {
            std.debug.print("the real-game recipe's Ask does not offer the art style \"{s}\"\n", .{style_look.label});
            return error.JourneyMissing;
        }
    }
    // Its first door is the question, with the tool's own words.
    try std.testing.expectEqualStrings("ask_person", recipe.tools[0]);

    var lines: [16][]const u8 = undefined;
    const count = barLines(text, &lines);
    const bar = [_][]const u8{ "**Looks made**", "**Sounds made**", "**A whole game**", "**Feels good**", "**Holds attention**", "**Runs**" };
    try std.testing.expectEqual(bar.len, count);
    for (bar, lines[0..count]) |name, line| {
        if (std.mem.indexOf(u8, line, name) == null or std.mem.indexOf(u8, line, "Evidence:") == null) {
            std.debug.print("the bar's line for {s} is \"{s}\"; it needs the name and its evidence\n", .{ name, line });
            return error.BarLineIncomplete;
        }
    }
}

/// The index of the first step in `steps` calling `tool` whose arguments
/// contain `needle`, or null.
fn stepIndex(steps: []const recipes.Step, tool: []const u8, needle: []const u8) ?usize {
    for (steps, 0..) |step, index| {
        if (std.mem.eql(u8, step.tool, tool) and std.mem.indexOf(u8, step.args, needle) != null) return index;
    }
    return null;
}

test "the real-game recipe shows the look before the layout: the hero and one piece made, rendered and approved, then the greybox, labelled, in the plan's order" {
    // Fox run 5 (2026-10-18): the person asked for cel anime and art made in
    // Blender; the agent made 24 sounds, wrote a level generator and showed a
    // greybox of primitives after 17 minutes and $5.06 — and it was stopped
    // there. The look is shown and agreed first, and nothing runs out of
    // the plan's order.
    const recipe = recipes.find("real_game") orelse return error.RecipeMissing;
    const text = try render(recipe);
    defer allocator.free(text);
    for ([_][]const u8{
        "the hero", "ONE piece of the world", // what the look pass makes
        "`set_art_style`", "the Art recipe", "kit", // in their style, from their source
        "`blender_render`", "turntable", "three_quarter", "`screenshot`", // rendered
        "\"Is this the look?\"", // asked
        "only after that yes", "the approved pieces", // the layout waits for it, and uses them
        "\"layout only — the art comes in pass N\"", // a greybox shown says what it is
        "in the plan's order", "No sound, screens or level before the look is approved", // the order holds
        "goes into the scene the\nmoment it exists", "`set_environment`) and a ground", "a stage's `spawn`", // and the person watches
    }) |needle| {
        if (std.mem.indexOf(u8, text, needle) == null) {
            std.debug.print("the real-game recipe does not say \"{s}\"\n", .{needle});
            return error.LookPassMissing;
        }
    }
    // Its doors teach the render as well as the question.
    var renders = false;
    for (recipe.tools) |tool| renders = renders or std.mem.eql(u8, tool, "blender_render");
    try expect(renders);

    // The worked example runs in the same order: the style and a light to see
    // it in, the hero and the piece, a look at them, the question — and only
    // then the Light pass, the music.
    const steps = recipe.example;
    const style_at = stepIndex(steps, "set_art_style", "") orelse return error.NoStyleStep;
    const hero_at = stepIndex(steps, "spawn", "\"Player\"") orelse return error.NoHeroStep;
    const piece_at = stepIndex(steps, "spawn", "\"Island\"") orelse return error.NoPieceStep;
    const look_at = stepIndex(steps, "screenshot", "") orelse return error.NoLookStep;
    const asked_at = stepIndex(steps, "ask_person", "Is this the look?") orelse return error.NoLookQuestion;
    const first_light_at = stepIndex(steps, "set_environment", "\"preset\"") orelse return error.NoFirstLight;
    const light_at = stepIndex(steps, "set_environment", "\"hdri\"") orelse return error.NoLightStep;
    const music_at = stepIndex(steps, "spawn", "\"Music\"") orelse return error.NoMusicStep;
    try expect(style_at < hero_at and first_light_at < hero_at and hero_at < look_at and piece_at < look_at);
    try expect(look_at < asked_at and asked_at < light_at and asked_at < music_at);
    // No sound is wired before the question is answered.
    for (steps[0..asked_at]) |step| {
        if (std.mem.indexOf(u8, step.args, "play_sound") != null or std.mem.indexOf(u8, step.args, "\"Music\"") != null) {
            std.debug.print("the real-game example wires sound before the look is approved: {s} {s}\n", .{ step.tool, step.args });
            return error.SoundBeforeLook;
        }
    }
}

test "every component the real-game recipe names is registered, and the sidecar it shows is one the importer takes" {
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const recipe = recipes.find("real_game") orelse return error.RecipeMissing;
    const text = try render(recipe);
    defer allocator.free(text);

    // A backticked PascalCase word is a component (`FollowCamera`, `HitFlash`).
    var named: usize = 0;
    var parts = std.mem.splitScalar(u8, text, '`');
    var inside = false;
    while (parts.next()) |part| : (inside = !inside) {
        if (!inside or part.len < 2 or !std.ascii.isUpper(part[0])) continue;
        const identifier = for (part) |char| {
            if (!std.ascii.isAlphanumeric(char)) break false;
        } else true;
        if (!identifier) continue;
        if (registry.getMetaByName(part) == null) {
            std.debug.print("the real-game recipe names `{s}`, which is no component of this engine\n", .{part});
            return error.UnknownComponent;
        }
        named += 1;
    }
    for ([_][]const u8{ "Environment", "PostProcess", "Music", "AudioSource", "FollowCamera", "HitFlash", "ParticleEmitter", "PlayerController", "Animator" }) |name| {
        var quoted: [40]u8 = undefined;
        if (std.mem.indexOf(u8, text, try std.fmt.bufPrint(&quoted, "`{s}`", .{name})) == null) {
            std.debug.print("the real-game recipe does not name `{s}`\n", .{name});
            return error.ComponentNotTaught;
        }
    }
    try expect(named >= 9);

    // The model-sizing sidecar it prints parses, and says something.
    try expect(std.mem.indexOf(u8, text, recipes.model_sidecar_example) != null);
    var diag = import_settings.Diag{};
    const settings = import_settings.parse(allocator, recipes.model_sidecar_example, &diag) catch |err| {
        std.debug.print("the recipe's sidecar {s} does not parse: {s}\n", .{ recipes.model_sidecar_example, diag.message() });
        return err;
    };
    try expect(!settings.isDefault());
    // The import steps name the download folder by one placeholder, which the
    // end-to-end test (mcp/agent_recipes_tool_tests.zig) fills in.
    try expect(std.mem.indexOf(u8, text, recipes.download_placeholder) != null);
}

/// Whether the editor's session calls `name` with no approval card: it is on
/// the allowlist every agent CLI is given (`agent/api.zig`, `engine_tool_names`).
fn raisesNoCard(name: []const u8) bool {
    for (agent_api.engine_tool_names) |allowed| {
        if (std.mem.eql(u8, allowed, name)) return true;
    }
    return false;
}

fn hasStep(steps: []const recipes.Step, tool: []const u8, needle: []const u8) bool {
    for (steps) |step| {
        if (std.mem.eql(u8, step.tool, tool) and std.mem.indexOf(u8, step.args, needle) != null) return true;
    }
    return false;
}

test "the first-look recipe builds a playable first version from the engine's own pieces with no approval card, then ends on ONE question offering the full art pass" {
    // The first hour's
    // first turn ("a top-down game where I'm a fox collecting mushrooms in a
    // forest") asked two cards of questions, planned for 15 minutes, raised
    // about 40 approval cards (curl, unzip, Python, web searches, nine
    // fetches) and showed its first look after 25 min 55 s and $7.68.
    const recipe = recipes.find("first_look") orelse return error.FirstLookRecipeMissing;
    const text = try render(recipe);
    defer allocator.free(text);

    // Every door and every call but the question raises no card.
    for (recipe.tools) |name| {
        if (std.mem.eql(u8, name, "ask_person")) continue;
        if (!raisesNoCard(name)) {
            std.debug.print("the first-look recipe teaches `{s}`, which raises an approval card\n", .{name});
            return error.ApprovalCard;
        }
    }
    var questions: usize = 0;
    for ([_][]const recipes.Step{ recipe.example, recipe.verify }) |steps| {
        for (steps) |step| {
            if (std.mem.eql(u8, step.tool, "ask_person")) {
                questions += 1;
                continue;
            }
            if (!raisesNoCard(step.tool)) {
                std.debug.print("the first-look recipe calls `{s}`, which raises an approval card\n", .{step.tool});
                return error.ApprovalCard;
            }
        }
    }
    // ONE question, the last call, after the game was played, seen, checked and kept.
    try std.testing.expectEqual(@as(usize, 1), questions);
    const verify = recipe.verify;
    try expect(std.mem.eql(u8, verify[verify.len - 1].tool, "ask_person"));
    for ([_][]const u8{ "play_look", "check", "checkpoint" }) |tool| {
        if (!hasStep(verify, tool, "")) {
            std.debug.print("the first look is not verified with `{s}` before the question\n", .{tool});
            return error.VerifyMissing;
        }
    }
    // The question offers the full art pass first (recommended), and more gameplay.
    const question = verify[verify.len - 1].args;
    const art_at = std.mem.indexOf(u8, question, "Full art") orelse return error.ArtPassNotOffered;
    const gameplay_at = std.mem.indexOf(u8, question, "gameplay") orelse return error.GameplayNotOffered;
    try expect(art_at < gameplay_at);
    try expect(std.mem.indexOf(u8, question, "\"recommended\":true") != null);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, question, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.object.get("questions").?.array.items.len);

    // Something to look at before anything else is made: the ground, who stands
    // on it, the light and the sky.
    for ([_][2][]const u8{ .{ "place", "\"Ground\"" }, .{ "set_environment", "\"preset\"" } }) |pair| {
        const at = stepIndex(recipe.example, pair[0], pair[1]) orelse return error.NothingToLookAt;
        try expect(at < 2);
    }

    // The loop, from the engine's own pieces: a player, a pickup with its made
    // sound, a count on screen, a camera that follows, made music.
    for ([_][2][]const u8{
        .{ "place", "\"PlayerController\"" }, .{ "place", "\"Collectible\"" },
        .{ "place", "\"Variables\"" },        .{ "place", "\"Label\"" },
        .{ "spawn", "\"Music\"" },            .{ "set_component", "\"FollowCamera\"" },
        .{ "make_sound", "" },                .{ "make_music", "" },
    }) |pair| {
        if (!hasStep(recipe.example, pair[0], pair[1])) {
            std.debug.print("the first-look example has no `{s}` with {s}\n", .{ pair[0], pair[1] });
            return error.LoopMissing;
        }
    }

    // What it says: build at once, no web, downloads or shell, then the one
    // card, and the full pass by the name of its recipe.
    try expect(recipes.find("real_game") != null);
    for ([_][]const u8{
        "do not ask first", "too vague", // the question waits, unless the idea cannot start
        "No web search, downloads, shell", // the first hour's ~40 cards
        "**Something to look at in your first answer**", "one `place`",   "the moment it exists", // four minutes of the template's cube
        "`make_sound`",                                  "`make_music`",  "ONE `ask_person` card",
        "\"What next?\"",                                "**real_game**", "End the turn",
    }) |needle| {
        if (std.mem.indexOf(u8, text, needle) == null) {
            std.debug.print("the first-look recipe does not say \"{s}\"\n", .{needle});
            return error.FirstLookMissing;
        }
    }
    // The first real first look (2026-12-05) raised 13 approval cards — 7
    // `destroy` (the template's pickups, enemies and finish), a `rename`, 3
    // `make_prefab` and 2 `transform` — and the recipe then named them as ones
    // to leave for later. They are project edits now: the recipe names
    // them as free, and every one it names really runs without a card.
    if (std.mem.indexOf(u8, text, "raise no card") == null) return error.FirstLookMissing;
    for ([_][]const u8{ "destroy", "rename", "transform", "place", "make_prefab", "save_scene" }) |name| {
        var buffer: [40]u8 = undefined;
        const quoted = try std.fmt.bufPrint(&buffer, "`{s}`", .{name});
        if (std.mem.indexOf(u8, text, quoted) == null) {
            std.debug.print("the first-look recipe does not name `{s}` as a project edit with no card\n", .{name});
            return error.ProjectEditUnnamed;
        }
        if (!raisesNoCard(name)) {
            std.debug.print("the first-look recipe says `{s}` raises no card, and it asks the person\n", .{name});
            return error.StaleApprovalClaim;
        }
    }
    // The style waits for the full pass, whose questions choose it.
    for ([_][]const u8{ "`set_art_style`", "waits for the full pass" }) |needle| {
        if (std.mem.indexOf(u8, text, needle) == null) {
            std.debug.print("the first-look recipe does not say \"{s}\"\n", .{needle});
            return error.FirstLookMissing;
        }
    }
    // The template's pieces are retuned with `set_component`, and the ones the
    // idea has no use for go with `destroy`.
    if (std.mem.indexOf(u8, text, "`set_component`") == null) return error.FirstLookMissing;
    if (std.mem.indexOf(u8, text, "`destroy` a piece the idea has no use for") == null) return error.FirstLookMissing;
}

test "the art recipe gives every model its call in one message, and each its place in the scene" {
    const recipe = recipes.find("art") orelse return error.RecipeMissing;
    const text = try render(recipe);
    defer allocator.free(text);
    for ([_][]const u8{ "**Every model in ONE message**", "side by side", "a plain box until it is made", "a list of rows for copies" }) |needle| {
        if (std.mem.indexOf(u8, text, needle) == null) {
            std.debug.print("the art recipe does not say \"{s}\"\n", .{needle});
            return error.SideBySideMissing;
        }
    }
    // Each model it makes stands somewhere, in rows `place` takes.
    var placed: usize = 0;
    for (recipe.example) |step| {
        if (!std.mem.eql(u8, step.tool, "blender_stage")) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, step.args, .{});
        defer parsed.deinit();
        const given = parsed.value.object.get("spawn") orelse continue;
        const rows: []const std.json.Value = if (given == .array) given.array.items else &.{given};
        for (rows) |row| for (row.object.keys()) |key| {
            var known = false;
            for ([_][]const u8{ "name", "position", "rotation", "scale", "components" }) |name| known = known or std.mem.eql(u8, name, key);
            try expect(known);
        };
        placed += rows.len;
    }
    try expect(placed >= 3);
}

test "a tool's gist is its first sentence, cut at a word when it runs long" {
    try std.testing.expectEqualStrings("Start running the scene (systems tick, scripts run).", recipes.firstSentence("Start running the scene (systems tick, scripts run).", 150));
    try std.testing.expectEqualStrings("Load a scene file (project-relative path, e.g. scenes/main.json).", recipes.firstSentence("Load a scene file (project-relative path, e.g. scenes/main.json). mode replace…", 150));
    try std.testing.expectEqualStrings("One two", recipes.firstSentence("One two three four.", 9));
    try expect(recipes.wasCut("One two three four.", 9));
    try expect(!recipes.wasCut("One two.", 150));
    try expect(!recipes.wasCut("No full stop at all", 150));
}

test "each recipe is a file of its own under .zigame/recipes/, named by its key, with one line on when to read it" {
    for (&recipes.all, 0..) |*recipe, index| {
        var buffer: [96]u8 = undefined;
        const wanted = try std.fmt.bufPrint(&buffer, "{s}/{s}.md", .{ recipes.dir_path, recipe.key });
        const path = recipes.pathFor(recipe.key) orelse return error.NoRecipePath;
        try std.testing.expectEqualStrings(wanted, path);
        try std.testing.expectEqualStrings(path, recipes.paths[index]);
        // A key is a file name on every system: lower case, digits, `_`.
        for (recipe.key) |char| try expect(std.ascii.isLower(char) or std.ascii.isDigit(char) or char == '_');
        // The index's line on when to read it: one line, and short.
        if (recipe.when.len == 0 or recipe.when.len > 120 or std.mem.indexOfScalar(u8, recipe.when, '\n') != null) {
            std.debug.print("recipe {s}'s `when` is \"{s}\": one line of at most 120 bytes\n", .{ recipe.key, recipe.when });
            return error.WhenLine;
        }
        // The file is that recipe alone: its title is its heading, and no
        // other recipe's heading is in it.
        const text = try render(recipe);
        defer allocator.free(text);
        var heading: [128]u8 = undefined;
        try expect(std.mem.startsWith(u8, text, try std.fmt.bufPrint(&heading, "# {s}\n", .{recipe.title})));
        for (&recipes.all) |*other| {
            if (other == recipe) continue;
            if (std.mem.indexOf(u8, text, try std.fmt.bufPrint(&heading, "# {s}\n", .{other.title})) != null) return error.TwoRecipesInOneFile;
        }
    }
    try std.testing.expect(recipes.pathFor("no_such_recipe") == null);
    // The old single file is gone from the paths an agent is pointed at.
    for (recipes.paths) |path| try expect(!std.mem.eql(u8, path, recipes.legacy_file_path));
}

test "the guide's index says once where the recipes are, gives each a line on when to read it, and says to read the one a step needs" {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try recipes.writeIndex(&out.writer);
    const index = out.written();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, index, recipes.dir_path));
    try expect(std.mem.indexOf(u8, index, "`" ++ recipes.dir_path ++ "/<name>.md`") != null);
    for (&recipes.all) |*recipe| {
        var buffer: [512]u8 = undefined;
        const line = try std.fmt.bufPrint(&buffer, "\n- **{s}**: {s}\n", .{ recipe.key, recipe.when });
        if (std.mem.indexOf(u8, index, line) == null) {
            std.debug.print("the index has no line \"{s}\":\n{s}\n", .{ line, index });
            return error.RecipeNotIndexed;
        }
    }
    try expect(std.mem.indexOf(u8, index, "Read the one recipe a step needs") != null);
    try expect(std.mem.indexOf(u8, index, recipes.legacy_file_path) == null);
}

test "each recipe file stays inside its own budget, and no budget is past the ceiling one read may cost" {
    // Every recipe past its budget is named, not only the first.
    var over: usize = 0;
    for (&recipes.all) |*recipe| {
        try expect(recipe.budget <= recipe_budget_ceiling_bytes);
        const text = try render(recipe);
        defer allocator.free(text);
        if (text.len > recipe.budget) {
            std.debug.print("recipe {s} is {d} bytes; its budget is {d}\n", .{ recipe.key, text.len, recipe.budget });
            over += 1;
        }
    }
    if (over != 0) return error.RecipeOverBudget;
    // The guide read on every turn carries the index, never a recipe's body.
    const manifest = manifest_mod.Manifest{ .name = "Budget" };
    const guide = try agent_files.renderGuide(allocator, &manifest);
    defer allocator.free(guide);
    for (&recipes.all) |*recipe| {
        try expect(std.mem.indexOf(u8, guide, recipe.intro) == null);
        try expect(std.mem.indexOf(u8, guide, recipe.when) != null);
    }
}

test "the Tripo recipe is offered once where it does the job better: the index leads to it from what a person wants, a no is kept, and every paid step still asks" {
    // "Never offer it unasked": nobody who did not know Tripo heard of it.
    const recipe = recipes.find("tripo") orelse return error.TripoRecipeMissing;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try recipes.writeIndex(&out.writer);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    const line = while (lines.next()) |each| {
        if (std.mem.startsWith(u8, each, "- **tripo**: ")) break each;
    } else return error.RecipeNotIndexed;
    try expect(line.len <= 120);
    for ([_][]const u8{ "picture", "Blender", "offer it once", "after a no" }) |words| {
        if (std.mem.indexOf(u8, line, words) == null) {
            std.debug.print("the index does not say \"{s}\" of the tripo recipe: {s}\n", .{ words, line });
            return error.NotLedTo;
        }
    }

    const text = try render(recipe);
    defer allocator.free(text);
    for ([_][]const u8{
        "Blender comes first", // the first way stays the first
        "a picture of theirs", "organic", "good enough", // when it fits
        "once, in one sentence", "what it costs", // how
        "`" ++ offers.path ++ "`", "`" ++ offers.line ++ "`", "After a no", // and what is heard is kept
        "ask before you spend", // a yes in a file is nobody's leave
        "the person is asked", "never ask for the key in chat", // the money and the key are theirs
    }) |needle| {
        if (std.mem.indexOf(u8, text, needle) == null) {
            std.debug.print("the tripo recipe does not say \"{s}\":\n{s}\n", .{ needle, recipe.intro });
            return error.OfferRuleMissing;
        }
    }
    // The tools that spend are the person's to approve, whatever they said before.
    try expect(!raisesNoCard("tripo_generate"));
}

test "the publish recipe says what a certificate does on each system, not that it takes the warning off" {
    const text = try render(recipes.find("publish") orelse return error.PublishRecipeMissing);
    defer allocator.free(text);
    for ([_][]const u8{ "paid by the year", "puts their name on a download", "on Windows only with time", "Smart App Control" }) |words| {
        if (std.mem.indexOf(u8, text, words) == null) {
            std.debug.print("the publish recipe does not say \"{s}\"\n", .{words});
            return error.OfferRuleMissing;
        }
    }
    try expect(std.mem.indexOf(u8, text, "takes the warning off") == null);
}

test "the fighting recipe: the index leads to it from a person's own words, it raises no card, it points at the moves file's format and says what to do where the engine will surprise" {
    // Run 7 (2026-12-06): asked for a fighting game, the agent searched
    // `.zigame/` seven times for a format nothing there had.
    const recipe = recipes.find("fighting") orelse return error.FightingRecipeMissing;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try recipes.writeIndex(&out.writer);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    const line = while (lines.next()) |each| {
        if (std.mem.startsWith(u8, each, "- **fighting**: ")) break each;
    } else return error.RecipeNotIndexed;
    for ([_][]const u8{ "fighting game", "versus", "combo" }) |words| {
        if (std.ascii.findIgnoreCase(line, words) == null) {
            std.debug.print("the index does not lead to the fighting recipe from \"{s}\": {s}\n", .{ words, line });
            return error.NotLedTo;
        }
    }

    for (recipe.tools) |name| try expect(raisesNoCard(name));
    for ([_][]const recipes.Step{ recipe.example, recipe.verify }) |steps| {
        for (steps) |step| {
            if (raisesNoCard(step.tool)) continue;
            std.debug.print("the fighting recipe calls `{s}`, which raises an approval card\n", .{step.tool});
            return error.ApprovalCard;
        }
    }
    // Inside the ordinary budget: the format is a file of its own.
    try std.testing.expectEqual(recipes.default_budget_bytes, recipe.budget);

    const text = try render(recipe);
    defer allocator.free(text);
    for ([_][]const u8{
        moves_format.format_path,
        moves_format.fighter.path,
        moves_format.cpu.path,
        "zigame.fight",
        // What bit Run 7, each with what to do instead.
        "input_prefix",
        "meter",
        "slow motion",
        "`look_height`",
        "facing.lua",
    }) |needle| {
        if (std.mem.indexOf(u8, text, needle) == null) {
            std.debug.print("the fighting recipe does not say \"{s}\"\n", .{needle});
            return error.FightingMissing;
        }
    }
}
