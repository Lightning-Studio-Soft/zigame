//! **Lean answers** (round 16): what an engine tool
//! answers stays in the agent's context for the rest of its turn, so the
//! seven tools whose answers were largest in the fox runs (`import_assets`
//! 28k–60k characters, `list_assets` 37k, `list_entities` 28k, `get_schema`
//! 20k–24k, `run_tests` 9k–22k, `run_lua` 22k, `logs` 12k) answer a summary by
//! default and the whole thing on request — and `get_art_style` (10k, fox run
//! 5, read to name three looks) since 2026-10-18. Each test here calls one tool on a
//! template or example project, made as big as a built game gets, the way the
//! agent does (`tools.call` through `Session.agentOps`), holds the default
//! answer under `answer_budget.ceiling`, and reads the detail back through the
//! tool's own arguments. `get_schema` of ONE component is the one exception
//! (`schema_ceiling`, the reason beside it).
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const tools = @import("tools.zig");
const answer_budget = @import("answer_budget.zig");
const ops_mod = @import("../ops/ops.zig");
const log_buffer = @import("../ops/log_buffer.zig");
const art_styles = @import("../project/art_styles.zig");
const blocking_io = @import("../util/blocking_io.zig");
const figures = @import("../animation/figure_fixture.zig");
const frame_report_fixture = @import("../ops/frame_report_fixture.zig");
const perf_mod = @import("../harness/perf.zig");
const lag_comp = @import("../net/lag_comp.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const fox_bytes = @embedFile("../assets/fixtures/Fox.glb");

test {
    _ = answer_budget;
    _ = @import("../schema/schema_summary.zig");
    // The time line tools are held to the same ceiling beside their other tests.
    _ = @import("timeline_tools_tests.zig");
}

/// One component's schema, asked for by name, may pass the ceiling: it is
/// the component's whole contract, the agent asks for it once to set its
/// fields, and the largest of the built-ins (`Material`, 59 fields in ~12.1k
/// characters minified with its derived titles dropped) is bounded by the
/// registry, not by what a game holds. Everything else stays under 4,000.
const schema_ceiling: usize = 12_500;

const Reply = struct {
    text: []const u8,
    failed: bool,
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    arena_state: std.heap.ArenaAllocator,

    fn init(template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, template, "proj", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session, .arena_state = .init(allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn arena(self: *Fixture) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    /// A folder beside the project (a download the agent imports from).
    fn outside(self: *Fixture, name: []const u8) ![]const u8 {
        const parent = std.fs.path.dirname(self.root).?;
        return std.fs.path.join(self.arena(), &.{ parent, name });
    }

    fn call(self: *Fixture, tool: []const u8, arguments_json: []const u8) !Reply {
        return callOn(self.session, self.root, self.arena(), tool, arguments_json);
    }

    fn json(self: *Fixture, text: []const u8) !std.json.ObjectMap {
        return (try std.json.parseFromSliceLeaky(std.json.Value, self.arena(), text, .{})).object;
    }
};

/// The tool as the agent calls it: through the mailbox's ops.
fn callOn(session: *ops_mod.Session, root: []const u8, scratch: std.mem.Allocator, tool: []const u8, arguments_json: []const u8) !Reply {
    const arguments = try std.json.parseFromSliceLeaky(std.json.Value, scratch, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(scratch);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    const ctx: tools.Context = .{ .arena = scratch, .io = std.testing.io, .ops = session.agentOps(), .project_dir = root };
    tools.call(ctx, tool, arguments.object, &out, &problem) catch |err| {
        std.debug.print("{s} {s}: {s} ({s})\n", .{ tool, arguments_json, @errorName(err), problem });
        return err;
    };
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, scratch, document.written(), .{});
    const content = parsed.object.get("content").?.array.items;
    // A failed chunk's words come first; the answer is the last block.
    const last = content[content.len - 1].object;
    const text = (last.get("text") orelse content[0].object.get("text").?).string;
    return .{ .text = text, .failed = parsed.object.get("isError") != null };
}

/// The default answer is under `ceiling` characters (what the model reads).
fn holdsBudget(tool: []const u8, text: []const u8, ceiling: usize) !void {
    if (text.len < ceiling) return;
    std.debug.print("\n{s} answered {d} characters by default; its budget is {d}. It begins:\n{s}\n", .{ tool, text.len, ceiling, text[0..@min(text.len, 600)] });
    return error.OverBudget;
}

fn contains(text: []const u8, needle: []const u8) bool {
    if (std.mem.indexOf(u8, text, needle) != null) return true;
    std.debug.print("\n\"{s}\" is not in:\n{s}\n", .{ needle, text[0..@min(text.len, 2000)] });
    return false;
}

fn integer(object: std.json.ObjectMap, key: []const u8) i64 {
    const value = object.get(key) orelse {
        std.debug.print("\nno \"{s}\" in the answer\n", .{key});
        return -1;
    };
    return value.integer;
}

fn rows(object: std.json.ObjectMap, key: []const u8) []const std.json.Value {
    const value = object.get(key) orelse return &.{};
    return value.array.items;
}

/// A level as big as the fox runs built: the example's scene and 250 coins.
fn buildLevel(fixture: *Fixture) !usize {
    const built = try fixture.call("run_lua", "{\"code\":\"for i = 1, 250 do local coin = zigame.world.spawn('Coin ' .. i) coin:add('MeshRenderer', { mesh = 'sphere', material = 'gold' }) coin:add('Collider', { shape = 'sphere', radius = 0.3 }) end return 250\"}");
    try expect(!built.failed);
    return (try fixture.session.ops().listEntities(fixture.arena())).len;
}

test "list_entities answers a 300-entity level as a page and a count, and every row through offset, a filter or detail" {
    var fixture = try Fixture.init("knockabout");
    defer fixture.deinit();
    const total = try buildLevel(&fixture);
    try expect(total > 280);

    const lean = try fixture.call("list_entities", "{}");
    try holdsBudget("list_entities", lean.text, answer_budget.ceiling);
    const page = try fixture.json(lean.text);
    try expectEqual(@as(i64, @intCast(total)), integer(page, "total"));
    const shown = rows(page, "entities");
    try expect(shown.len >= 20 and shown.len < total);
    try expect(contains(lean.text, "\"next\""));
    // Each row is what it was: an id, a name and the component names.
    try expect(shown[0].object.get("components").?.array.items.len > 0);

    // The next page starts where this one stopped.
    const next_json = try std.fmt.allocPrint(fixture.arena(), "{{\"offset\":{d}}}", .{shown.len});
    const next = try fixture.json((try fixture.call("list_entities", next_json)).text);
    const all_rows = try fixture.session.ops().listEntities(fixture.arena());
    try expectEqual(@as(i64, @intCast(all_rows[shown.len].id)), rows(next, "entities")[0].object.get("id").?.integer);

    // detail: every row.
    const everything = try fixture.json((try fixture.call("list_entities", "{\"detail\":true}")).text);
    try expectEqual(total, rows(everything, "entities").len);

    // A filter narrows by name (any case), a component by what it holds.
    const coins = try fixture.json((try fixture.call("list_entities", "{\"filter\":\"coin 25\"}")).text);
    try expectEqual(@as(i64, 2), integer(coins, "matched")); // Coin 25 and Coin 250
    try expectEqual(@as(usize, 2), rows(coins, "entities").len);
    const cameras = try fixture.json((try fixture.call("list_entities", "{\"component\":\"Camera\"}")).text);
    try expect(rows(cameras, "entities").len >= 1);
    for (rows(cameras, "entities")) |row| {
        var has_camera = false;
        for (row.object.get("components").?.array.items) |name| has_camera = has_camera or std.mem.eql(u8, name.string, "Camera");
        try expect(has_camera);
    }
}

test "get_entities answers a 300-entity level's fields as a page, and every row through offset, components or detail" {
    var fixture = try Fixture.init("knockabout");
    defer fixture.deinit();
    const total = try buildLevel(&fixture);

    const lean = try fixture.call("get_entities", "{}");
    try holdsBudget("get_entities", lean.text, answer_budget.ceiling);
    const page = try fixture.json(lean.text);
    try expectEqual(@as(i64, @intCast(total)), integer(page, "matched"));
    const shown = rows(page, "entities");
    try expect(shown.len >= 3 and shown.len < total);
    try expect(contains(lean.text, "\"next\""));
    try expect(contains(lean.text, "offset"));
    // Each row holds the fields, not only the component names.
    try expect(shown[0].object.get("components").?.object.count() > 0);

    // The next page starts where this one stopped.
    const next_json = try std.fmt.allocPrint(fixture.arena(), "{{\"offset\":{d}}}", .{shown.len});
    const next = try fixture.json((try fixture.call("get_entities", next_json)).text);
    const all_rows = try fixture.session.ops().listEntities(fixture.arena());
    try expectEqual(@as(i64, @intCast(all_rows[shown.len].id)), rows(next, "entities")[0].object.get("id").?.integer);

    // One component a row: more rows fit; detail answers them all.
    const narrow = try fixture.call("get_entities", "{\"filter\":\"coin\",\"components\":[\"Collider\"]}");
    try holdsBudget("get_entities", narrow.text, answer_budget.ceiling);
    try expect(rows(try fixture.json(narrow.text), "entities").len > shown.len);
    const everything = try fixture.json((try fixture.call("get_entities", "{\"detail\":true}")).text);
    try expectEqual(total, rows(everything, "entities").len);
}

/// A Kenney-sized kit on disk: 150 sounds, a model, 30 FBX files the engine
/// does not read, and the kit's licence.
fn writeKit(fixture: *Fixture) ![]const u8 {
    const kit = try fixture.outside("kenney_impact-sounds");
    const io = blocking_io.io();
    try std.Io.Dir.cwd().createDirPath(io, kit);
    var kit_dir = try std.Io.Dir.cwd().openDir(io, kit, .{});
    defer kit_dir.close(io);
    try kit_dir.createDirPath(io, "Audio");
    try kit_dir.createDirPath(io, "Models/FBX format");
    try kit_dir.createDirPath(io, "Models/GLB format");
    var index: usize = 0;
    while (index < 150) : (index += 1) {
        const name = try std.fmt.allocPrint(fixture.arena(), "Audio/impact_wood_heavy_{d:0>3}.ogg", .{index});
        const bytes = try std.fmt.allocPrint(fixture.arena(), "OggS impact {d}", .{index});
        try kit_dir.writeFile(io, .{ .sub_path = name, .data = bytes });
    }
    index = 0;
    while (index < 30) : (index += 1) {
        const name = try std.fmt.allocPrint(fixture.arena(), "Models/FBX format/crate_stack_large_{d:0>2}.fbx", .{index});
        try kit_dir.writeFile(io, .{ .sub_path = name, .data = "Kaydara FBX Binary" });
    }
    try kit_dir.writeFile(io, .{ .sub_path = "Models/GLB format/fox.glb", .data = fox_bytes });
    try kit_dir.writeFile(io, .{ .sub_path = "License.txt", .data = "Creative Commons Zero, CC0 http://creativecommons.org/publicdomain/zero/1.0/" });
    return kit;
}

test "import_assets answers a 180-file kit as counts, grouped skips and a few paths, and every file on request" {
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();
    const kit = try writeKit(&fixture);
    const arguments = try std.fmt.allocPrint(fixture.arena(), "{{\"paths\":[{f}],\"author\":\"Kenney\"}}", .{std.json.fmt(kit, .{})});

    const lean = try fixture.call("import_assets", arguments);
    try expect(!lean.failed);
    try holdsBudget("import_assets", lean.text, answer_budget.ceiling);
    const answer = try fixture.json(lean.text);
    try expectEqual(@as(i64, 151), integer(answer, "imported"));
    try expectEqual(@as(i64, 150), answer.get("by_kind").?.object.get("sound").?.integer);
    try expect(rows(answer, "files").len > 0 and rows(answer, "files").len < 151);
    try expect(integer(answer, "more_files") > 0);
    // The model comes first: it is what the agent places.
    try expect(contains(lean.text, "\"path\":\"assets/kenney_impact-sounds/Models/GLB format/fox.glb\""));
    // The thirty FBX files the engine cannot read are one group, named once.
    const skipped = rows(answer, "skipped");
    try expectEqual(@as(usize, 1), skipped.len);
    try expect(skipped[0].object.get("names").?.array.items.len <= 3);
    try expect(contains(lean.text, "30 *.fbx file(s)"));
    // The licence the kit's own file names still reaches the agent.
    try expect(contains(lean.text, "CC0-1.0"));
    // How to read the rest.
    try expect(contains(lean.text, "list_assets"));

    // detail: every file and every skipped name (a second import of the same
    // kit copies nothing: each file is already there).
    const detail_arguments = try std.fmt.allocPrint(fixture.arena(), "{{\"paths\":[{f}],\"detail\":true}}", .{std.json.fmt(kit, .{})});
    const full = try fixture.json((try fixture.call("import_assets", detail_arguments)).text);
    try expectEqual(@as(usize, 151), rows(full, "files").len);
    try expectEqual(@as(usize, 1), rows(full, "skipped").len);
}

test "list_assets answers a project holding a kit as counts and a page, and narrows by path and kind" {
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();
    const kit = try writeKit(&fixture);
    const arguments = try std.fmt.allocPrint(fixture.arena(), "{{\"paths\":[{f}],\"author\":\"Kenney\"}}", .{std.json.fmt(kit, .{})});
    try expect(!(try fixture.call("import_assets", arguments)).failed);
    const total = (try fixture.session.ops().listAssets(fixture.arena())).len;
    try expect(total > 150);

    const lean = try fixture.call("list_assets", "{}");
    try holdsBudget("list_assets", lean.text, answer_budget.ceiling);
    const page = try fixture.json(lean.text);
    try expectEqual(@as(i64, @intCast(total)), integer(page, "total"));
    try expect(rows(page, "assets").len >= 20 and rows(page, "assets").len < total);
    try expect(page.get("by_kind").?.object.get("sound").?.integer >= 150);
    try expect(contains(lean.text, "\"next\""));

    // A path filter (any case) and a kind.
    const tens = try fixture.json((try fixture.call("list_assets", "{\"filter\":\"IMPACT_WOOD_HEAVY_01\"}")).text);
    try expectEqual(@as(i64, 10), integer(tens, "matched"));
    try expectEqual(@as(usize, 10), rows(tens, "assets").len);
    const models = try fixture.call("list_assets", "{\"kind\":\"model\"}");
    try expect(contains(models.text, "assets/kenney_impact-sounds/Models/GLB format/fox.glb"));
    try expect(!contains_quiet(models.text, "\"kind\":\"sound\""));

    // detail: every file with its size and credits.
    const everything = try fixture.call("list_assets", "{\"detail\":true}");
    const all = try fixture.json(everything.text);
    try expectEqual(total, rows(all, "assets").len);
    try expect(contains(everything.text, "\"license\":\"CC0-1.0\""));
    try expect(contains(everything.text, "\"bytes\":"));
}

fn contains_quiet(text: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, text, needle) != null;
}

test "get_schema answers the component names when none is named, one component's schema when one is, and the scene file's on request" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();

    const names = try fixture.call("get_schema", "{}");
    try holdsBudget("get_schema", names.text, answer_budget.ceiling);
    const listed = try fixture.json(names.text);
    var saw_transform = false;
    var count: usize = 0;
    for (rows(listed, "components")) |name| {
        saw_transform = saw_transform or std.mem.eql(u8, name.string, "Transform");
        count += 1;
    }
    try expect(saw_transform and count > 50);
    try expect(contains(names.text, "ImportSettings"));

    // Every component's own schema, by name with full: the one exception, and minified.
    var largest: usize = 0;
    var largest_name: []const u8 = "";
    for (rows(listed, "components")) |name| {
        const arguments = try std.fmt.allocPrint(fixture.arena(), "{{\"component\":{f},\"full\":true}}", .{std.json.fmt(name.string, .{})});
        const one = try fixture.call("get_schema", arguments);
        try expect(!one.failed);
        try holdsBudget(name.string, one.text, schema_ceiling);
        try expect(std.mem.indexOfScalar(u8, one.text, '\n') == null);
        const schema = try fixture.json(one.text);
        try expect(std.mem.eql(u8, schema.get("title").?.string, name.string));
        if (one.text.len > largest) {
            largest = one.text.len;
            largest_name = name.string;
        }
    }
    std.debug.print("\nthe largest component schema: {s}, {d} characters\n", .{ largest_name, largest });
    // A field's title the schema derives from its name says nothing more and
    // is left out; one that says more stays.
    const spinner = try fixture.call("get_schema", "{\"component\":\"Spinner\",\"full\":true}");
    try expect(!contains_quiet(spinner.text, "\"title\":\"Degrees Per Second\""));
    try expect(contains(spinner.text, "\"degrees_per_second\":{"));

    // scene: the whole scene file's schema.
    const scene = try fixture.call("get_schema", "{\"scene\":true}");
    try expect(scene.text.len > 50_000);
    try expect(contains(scene.text, "\"$defs\""));
}

// Run 6 (2026-11-13): the agent read `.zigame/schema/` with `python3 -c`
// more than ten times, four to eight components a call, printing each
// field's default, enum and description, because the tool answered one
// component's whole JSON Schema (FollowCamera 3,516 characters). The
// default is now a line per field, several components at once.
test "get_schema's detail answers FollowCamera's whole text, a line per field, and eight components in one call" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();

    const one = try fixture.call("get_schema", "{\"component\":\"FollowCamera\",\"detail\":true}");
    try expect(!one.failed);
    const whole = try fixture.call("get_schema", "{\"component\":\"FollowCamera\",\"full\":true}");
    std.debug.print("\nFollowCamera: {d} characters a line per field, {d} as its JSON Schema\n", .{ one.text.len, whole.text.len });
    try expect(one.text.len * 10 < whole.text.len * 8);
    const answer = try fixture.json(one.text);
    const follow = answer.get("components").?.object.get("FollowCamera").?.object;
    try expect(contains(follow.get("about").?.string, "Keeps the camera on a target"));
    const fields = follow.get("fields").?.object;
    try expect(contains(fields.get("damping").?.string, "number 0..60; default 6. How quickly it catches up"));
    try expect(contains(fields.get("target").?.string, "entity id or null; default null. The entity the camera watches."));
    try expect(contains(fields.get("preset").?.string, "third_person|top_down|side_scroller|free; default third_person."));
    try expect(contains(fields.get("offset").?.string, "[3 numbers]; default [0,0,0]."));
    try expect(contains(fields.get("fade_occluders").?.string, "true|false; default"));

    // The eight the agent summarised in one shell call, in one tool call.
    const eight = try fixture.call("get_schema", "{\"components\":[\"PlayerController\",\"FollowCamera\",\"CharacterBody\",\"Mover\",\"Health\",\"Damage\",\"Respawn\",\"Collectible\"],\"detail\":true}");
    try expect(!eight.failed);
    var schemas: usize = 0;
    for ([_][]const u8{ "PlayerController", "FollowCamera", "CharacterBody", "Mover", "Health", "Damage", "Respawn", "Collectible" }) |name| {
        const arguments = try std.fmt.allocPrint(fixture.arena(), "{{\"component\":\"{s}\",\"full\":true}}", .{name});
        schemas += (try fixture.call("get_schema", arguments)).text.len;
    }
    std.debug.print("eight components: {d} characters, {d} as eight schemas\n", .{ eight.text.len, schemas });
    try expect(eight.text.len < schemas);
    const named = (try fixture.json(eight.text)).get("components").?.object;
    try expectEqual(@as(usize, 8), named.count());
    // A row table is one line, then a line per row field.
    try expect(contains(named.get("Health").?.object.get("fields").?.object.get("reactions[].do").?.string, "destroy|set_field|"));

    // Single fields, across components; a name that matches nothing is said.
    const narrow = try fixture.call("get_schema", "{\"components\":[\"Text.color\",\"Text.weight\",\"Button.reactions[].on\",\"Text.colour\"],\"detail\":true}");
    try expect(!narrow.failed);
    try holdsBudget("get_schema narrow", narrow.text, 1_500);
    const picked = try fixture.json(narrow.text);
    const text_fields = picked.get("components").?.object.get("Text").?.object.get("fields").?.object;
    try expectEqual(@as(usize, 2), text_fields.count());
    try expect(contains(text_fields.get("weight").?.string, "regular|bold"));
    try expectEqual(@as(usize, 1), picked.get("components").?.object.get("Button").?.object.get("fields").?.object.count());
    try expect(std.mem.eql(u8, rows(picked, "missing")[0].string, "Text.colour"));

    // An unknown component is named back, not an error for the rest.
    const unknown = try fixture.call("get_schema", "{\"components\":[\"Mover\",\"Wobbly\"],\"detail\":true}");
    try expect(!unknown.failed);
    try expect(std.mem.eql(u8, rows(try fixture.json(unknown.text), "missing")[0].string, "Wobbly"));
}

// The Lamplighter run (2026-12-13): twelve get_schema calls answered 128k
// characters, about 10,700 each. The default is the short form; `detail` is
// the one above.
test "get_schema answers eight components within the ceiling, each field with its type, range and default" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();

    const one = try fixture.call("get_schema", "{\"component\":\"FollowCamera\"}");
    try expect(!one.failed);
    try holdsBudget("get_schema FollowCamera", one.text, 2_600);
    try expect(contains(one.text, "FollowCamera: Keeps the camera on a target"));
    try expect(contains(one.text, "\n damping number 0..60 = 6: How quickly it catches up"));
    try expect(contains(one.text, "\n target entity id or null = null: The entity the camera watches\n"));
    try expect(contains(one.text, "\n preset third_person|top_down|side_scroller|free = third_person"));

    // The largest component: every field is still there, each saying what it is.
    const material = try fixture.call("get_schema", "{\"component\":\"Material\"}");
    try holdsBudget("get_schema Material", material.text, answer_budget.ceiling);
    const spelled = try fixture.call("get_schema", "{\"component\":\"Material\",\"detail\":true}");
    try holdsBudget("get_schema Material, detail", spelled.text, 9_500);
    std.debug.print("\nMaterial: {d} characters, {d} in full\n", .{ material.text.len, spelled.text.len });
    for ([_][]const u8{ "\n roughness ", "\n occlusion_texture ", "\n clearcoat ", "\n transmission ", "\n iridescence_thickness " }) |field| try expect(contains(material.text, field));

    const asked = [_][]const u8{ "PlayerController", "FollowCamera", "CharacterBody", "Mover", "Health", "Damage", "Respawn", "Collectible" };
    const eight = try fixture.call("get_schema", "{\"components\":[\"PlayerController\",\"FollowCamera\",\"CharacterBody\",\"Mover\",\"Health\",\"Damage\",\"Respawn\",\"Collectible\"]}");
    try expect(!eight.failed);
    try holdsBudget("get_schema eight", eight.text, answer_budget.ceiling);
    // What does not fit is named, never dropped.
    for (asked) |name| try expect(contains(eight.text, name));
    std.debug.print("eight components, short: {d} characters\n", .{eight.text.len});

    // Fields by name answer whole, a table with its columns.
    const narrow = try fixture.call("get_schema", "{\"components\":[\"Text.color\",\"Button.reactions\",\"Text.colour\",\"Wobbly\"]}");
    try expect(!narrow.failed);
    try holdsBudget("get_schema narrow, short", narrow.text, answer_budget.ceiling);
    try expect(contains(narrow.text, "\n reactions[].do destroy|set_field|"));
    try expect(contains(narrow.text, "no such component or field: Text.colour, Wobbly"));
    try expect((try fixture.call("get_schema", "{\"component\":\"Wobbly\"}")).failed);
}

const failing_tests =
    \\-- Eight cases that fail on purpose, each after a second of play.
    \\for n = 1, 8 do
    \\  test("case " .. n .. " fails on purpose after the player runs right", function(t)
    \\    t.load("scenes/main.json")
    \\    t.press("right", 0.5)
    \\    t.press("jump", 0.2)
    \\    t.step(20)
    \\    t.expect(false, "case " .. n .. " expected the player at the flag, and it is not there")
    \\  end)
    \\end
    \\
;

test "run_tests answers the failures in full and the passes as a count, and every case on request" {
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();

    // The template's own play tests pass: a few numbers.
    const passing = try fixture.call("run_tests", "{}");
    try holdsBudget("run_tests", passing.text, answer_budget.ceiling);
    const passed = try fixture.json(passing.text);
    try expect(passed.get("ok").?.bool);
    try expect(integer(passed, "passed") >= 5);
    try expect(rows(passed, "cases").len == 0);

    // Eight failures: each one's words and frame, the events before the first.
    // They replace the template's own cases, whose `t.expect_frame_ms(50)` is
    // a wall clock: on a loaded machine (or a Mac's Debug build) it made the
    // count 9 (2026-11-11), and the count is what this test is about.
    try fixture.session.project.writeFile("tests/play.lua", failing_tests);
    const failing = try fixture.call("run_tests", "{}");
    try holdsBudget("run_tests", failing.text, answer_budget.ceiling);
    const failed = try fixture.json(failing.text);
    try expect(!failed.get("ok").?.bool);
    try expectEqual(@as(i64, 8), integer(failed, "failed"));
    const failures = rows(failed, "failures");
    try expect(failures.len >= 3);
    try expect(contains(failing.text, "case 1 expected the player at the flag"));
    try expect(failures[0].object.get("frame") != null);
    try expect(failures[0].object.get("events") != null);
    try expect(failures.len == 8 or integer(failed, "more_failures") + @as(i64, @intCast(failures.len)) == 8);

    // detail: every case, passed or not, and each failure's events.
    const everything = try fixture.json((try fixture.call("run_tests", "{\"detail\":true}")).text);
    const cases = rows(everything, "cases");
    try expectEqual(@as(i64, @intCast(cases.len)), integer(everything, "passed") + integer(everything, "failed") + integer(everything, "skipped"));
    for (cases) |case| {
        if (std.mem.eql(u8, case.object.get("outcome").?.string, "failed")) try expect(case.object.get("events") != null);
    }
}

test "run_tests says how many tests asked about a picture that nobody looked at, and what looks at it" {
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();
    try fixture.session.project.writeFile("tests/play.lua",
        \\test("a picture that can never be right", function(t)
        \\  t.expect_pixels({}, { luma_min = 0.999, luma_max = 0.001 })
        \\end)
        \\test("no picture", function(t) t.step(1) end)
    );
    const lean = try fixture.json((try fixture.call("run_tests", "{}")).text);
    try expectEqual(@as(i64, 1), integer(lean, "passed"));
    try expectEqual(@as(i64, 1), integer(lean, "skipped"));
    try expectEqual(@as(i64, 1), integer(lean, "not_looked_at"));
    try expect(contains(lean.get("next").?.string, "1 test asks about a picture that nobody looked at: run `zigame test`"));

    const cases = rows(try fixture.json((try fixture.call("run_tests", "{\"detail\":true}")).text), "cases");
    try expectEqual(@as(usize, 2), cases.len);
    try expect(std.mem.eql(u8, cases[0].object.get("outcome").?.string, "skipped"));
    try expect(contains(cases[0].object.get("message").?.string, "nobody looked at the picture"));
    try expect(cases[1].object.get("message") == null);
}

test "run_lua answers a chunk that touched 300 entities and returned them all as a capped value and counts, and all of it on request" {
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();
    const chunk = "{\"code\":\"local made = {} for i = 1, 300 do made[i] = { entity = zigame.world.spawn('Marker ' .. i), label = 'marker number ' .. i } end return made\"}";

    const lean = try fixture.call("run_lua", chunk);
    try expect(!lean.failed);
    try holdsBudget("run_lua", lean.text, answer_budget.ceiling);
    const answer = try fixture.json(lean.text);
    try expect(integer(answer, "value_chars") > 4_000);
    try expect(answer.get("value") == null);
    try expect(rows(answer, "touched").len < 300);
    try expectEqual(@as(i64, 300), answer.get("touched_counts").?.object.get("spawned").?.integer);
    try expect(contains(lean.text, "detail"));

    // A small answer is the whole answer.
    const small = try fixture.json((try fixture.call("run_lua", "{\"code\":\"return { coins = 3 }\"}")).text);
    try expectEqual(@as(i64, 3), small.get("value").?.object.get("coins").?.integer);

    // detail: the whole value and every entity touched.
    const again = "{\"code\":\"local made = {} for i = 1, 300 do made[i] = zigame.world.spawn('Again ' .. i) end return made\",\"detail\":true}";
    const full = try fixture.json((try fixture.call("run_lua", again)).text);
    try expectEqual(@as(usize, 300), full.get("value").?.array.items.len);
    try expectEqual(@as(usize, 300), rows(full, "touched").len);
}

test "play_look answers 24 moments of a noisy game within the ceiling: a line each, and says what it left out" {
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();
    // Twelve different events every frame.
    try fixture.session.project.writeFile("scripts/noisy.lua",
        \\function on_update(self, dt)
        \\  for i = 1, 12 do zigame.emit("something_happened_" .. i) end
        \\end
    );
    _ = try fixture.call("spawn", "{\"name\":\"Noisy\",\"components\":{\"Transform\":{},\"Script\":{\"path\":\"scripts/noisy.lua\"}}}");
    var moments: std.Io.Writer.Allocating = .init(fixture.arena());
    for (0..24) |index| {
        if (index > 0) try moments.writer.writeAll(",");
        try moments.writer.print("{{\"name\":\"moment number {d}\",\"frames\":5,\"look\":[],\"perf\":true,\"read\":[\"Noisy.Transform\",\"Noisy.Script\"]}}", .{index + 1});
    }
    const reply = try fixture.call("play_look", try std.fmt.allocPrint(fixture.arena(), "{{\"moments\":[{s}]}}", .{moments.written()}));
    try expect(!reply.failed);
    try holdsBudget("play_look", reply.text, answer_budget.ceiling);
    // Every moment has its line, the last one too, and the answer says it is not all of it.
    try expect(contains(reply.text, "moment number 1"));
    try expect(contains(reply.text, "24 moment number 24: frame 120 (+5)"));
    try expect(contains(reply.text, "ask for fewer at once"));
}

test "logs answers the newest lines within the budget, repeats folded, and older ones through since, level and detail" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    // A full buffer: 170 lines of a script's chatter, then one error thirty times.
    var index: usize = 0;
    while (index < 170) : (index += 1) {
        var buffer: [160]u8 = undefined;
        const line = try std.fmt.bufPrint(&buffer, "spawned wave {d}: 12 enemies at the north gate, the player has 3 lives and 1200 points left", .{index});
        log_buffer.pushScoped(.info, "script", line);
    }
    index = 0;
    while (index < 30) : (index += 1) log_buffer.pushScoped(.err, "script", "scripts/enemy.lua:14: attempt to index a nil value (field 'target')");

    const lean = try fixture.call("logs", "{}");
    try holdsBudget("logs", lean.text, answer_budget.ceiling);
    // The error is there once, with its count; the newest chatter before it too.
    try expect(contains(lean.text, "attempt to index a nil value (field 'target') (x30)"));
    try expectEqual(@as(usize, 1), std.mem.count(u8, lean.text, "attempt to index"));
    try expect(contains(lean.text, "spawned wave 169:"));
    try expect(contains(lean.text, "since"));

    // since: only what came after a line.
    const snapshot = log_buffer.lock();
    const total = snapshot.len();
    const tenth_last = snapshot.get(total - 11).seq;
    snapshot.unlock();
    const since_json = try std.fmt.allocPrint(fixture.arena(), "{{\"since\":{d}}}", .{tenth_last});
    const newer = try fixture.call("logs", since_json);
    try expect(!contains_quiet(newer.text, "spawned wave"));
    try expect(contains(newer.text, "(x10)"));

    // level: the errors and warnings alone.
    const errors = try fixture.call("logs", "{\"level\":\"warning\"}");
    try expect(!contains_quiet(errors.text, "spawned wave"));
    try expect(contains(errors.text, "(x30)"));

    // detail: every line asked for, none folded.
    const everything = try fixture.call("logs", "{\"max\":200,\"detail\":true}");
    try expectEqual(@as(usize, 30), std.mem.count(u8, everything.text, "attempt to index"));
    try expect(contains(everything.text, "spawned wave 0:"));
}

test "effects answers the ready ones and a project's own as a page of few words, and every one through offset, a filter or its name" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    var folder = try std.Io.Dir.cwd().openDir(std.testing.io, fixture.root, .{});
    defer folder.close(std.testing.io);
    try folder.createDirPath(std.testing.io, "effects");
    for (0..90) |number| {
        const file = try std.fmt.allocPrint(fixture.arena(), "effects/spell_{d:0>2}.effect.json", .{number});
        try folder.writeFile(std.testing.io, .{ .sub_path = file, .data = "{\"about\": \"A spell of the tower: a ring that opens over the floor, with embers. It ends by itself.\", \"length\": 1, \"emitters\": [{\"name\": \"embers\", \"burst\": 9}]}" });
    }
    const lean = try fixture.call("effects", "{}");
    try holdsBudget("effects", lean.text, answer_budget.ceiling);
    try expect(contains(lean.text, "spell_00 (own file): A spell of the tower\n") and contains(lean.text, "then the ready ones"));

    // Page after page, each effect once, and the ready ones after them.
    var seen: usize = 0;
    var fires: usize = 0;
    var next: usize = 0;
    for (0..20) |_| {
        const page = try fixture.call("effects", try std.fmt.allocPrint(fixture.arena(), "{{\"offset\":{d}}}", .{next}));
        try holdsBudget("effects", page.text, answer_budget.ceiling);
        const before = seen;
        for (0..90) |number| {
            if (contains_quiet(page.text, try std.fmt.allocPrint(fixture.arena(), "spell_{d:0>2} (own file): A spell of the tower\n", .{number}))) seen += 1;
        }
        fires += @intFromBool(contains_quiet(page.text, "\nfire: A camp fire"));
        const at = std.mem.indexOf(u8, page.text, "offset=") orelse break;
        const digits = std.mem.sliceTo(page.text[at + "offset=".len ..], ' ');
        next = try std.fmt.parseInt(usize, digits, 10);
        try expect(seen > before or next < 90);
    }
    try expectEqual(@as(usize, 90), seen);
    try expectEqual(@as(usize, 1), fires);

    const some = try fixture.call("effects", "{\"filter\":\"SPELL_1\"}");
    try expect(contains(some.text, "spell_10 (own file)") and contains(some.text, "spell_19 (own file)"));
    try expect(!contains_quiet(some.text, "spell_20") and !contains_quiet(some.text, "offset="));
    try expect(contains((try fixture.call("effects", "{\"filter\":\"no such thing\"}")).text, "No effect has `no such thing`"));
    const one = try fixture.call("effects", "{\"name\":\"spell_07\"}");
    try expect(contains(one.text, "It ends by itself.") and contains(one.text, "\"burst\": 9"));
}

test "get_art_style answers each look's name, label and summary and the project's own style, and what each writes on request" {
    // Fox run 5 (2026-10-18): 10,322 characters of every style's full
    // settings, read before the first question only to name three looks.
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();

    const lean = try fixture.call("get_art_style", "{}");
    try holdsBudget("get_art_style", lean.text, answer_budget.ceiling);
    const brief = try fixture.json(lean.text);
    try expect(brief.get("style").? == .null);
    const styles = rows(brief, "styles");
    try expectEqual(art_styles.looks.len, styles.len);
    for (art_styles.looks, styles) |look, row| {
        try std.testing.expectEqualStrings(@tagName(look.style.?), row.object.get("name").?.string);
        try std.testing.expectEqualStrings(look.label, row.object.get("label").?.string);
        try std.testing.expectEqualStrings(look.summary, row.object.get("summary").?.string);
        // The values and the hints are the detail's.
        try expect(row.object.get("material") == null);
        try expect(row.object.get("hints") == null);
    }
    try expect(contains(lean.text, "detail: true"));

    // detail: what each style writes, and its hints — the op's whole answer.
    const whole = try fixture.call("get_art_style", "{\"detail\":true}");
    const full = try fixture.json(whole.text);
    try expectEqual(art_styles.looks.len, rows(full, "styles").len);
    for (rows(full, "styles")) |row| {
        try expect(row.object.get("material") != null);
        try expect(row.object.get("hints").?.object.get("assets").?.string.len > 20);
    }
    try expect(full.get("owned") != null);

    // The project's own style, once project.json names one.
    try fixture.session.project.setManifestKey(allocator, "art_style", "{\"style\":\"toon\"}");
    const styled = try fixture.json((try fixture.call("get_art_style", "{}")).text);
    try std.testing.expectEqualStrings("toon", styled.get("style").?.string);
}

test "adversarial: history with many commits stays within answer_budget.ceiling by default" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "hist" });
    defer allocator.free(root);
    try test_project.createWithGit(root, "empty", "hist");
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();

    var step: usize = 0;
    while (step < 45) : (step += 1) {
        const note = try std.fmt.allocPrint(scratch, "checkpoint step {d}: tuned camera, lighting, island scatter and enemy patrol timing", .{step});
        try session.project.writeFile("notes.txt", note);
        _ = try session.ops().checkpoint(scratch, .{ .summary = note });
    }

    const arguments = try std.json.parseFromSliceLeaky(std.json.Value, scratch, "{}", .{});
    var document: std.Io.Writer.Allocating = .init(scratch);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    const ctx: tools.Context = .{ .arena = scratch, .io = std.testing.io, .ops = session.agentOps(), .project_dir = root };
    try tools.call(ctx, "history", arguments.object, &out, &problem);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, scratch, document.written(), .{});
    const content = parsed.object.get("content").?.array.items;
    const text = content[content.len - 1].object.get("text").?.string;
    try holdsBudget("history", text, answer_budget.ceiling);
}

test "upgrade_report answers the worst differences of a long report within the ceiling, and every one with detail" {
    const upgrade_ops = @import("../ops/upgrade_ops.zig");
    const upgrade = @import("../project/upgrade.zig");
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const scratch = fixture.arena();
    // The copy's path and each picture's are in the answer, and they are as
    // long as the machine's folders make them: the answer fits whatever the
    // cache's depth, so it is tried at a range of them.
    const pad: [240]u8 = @splat('x');
    // Nor does a checkout in a very deep folder change that. Elsewhere a whole path may
    // only be a quarter as long.
    const deepest: usize = if (@import("builtin").os.tag == .linux) 2400 else pad.len;
    var length: usize = 0;
    while (length <= deepest) : (length += if (length < pad.len) 16 else pad.len) {
        var name: std.ArrayList(u8) = .empty;
        try name.print(scratch, "upgrades{s}", .{pad[0..@min(length, pad.len)]});
        for (1..@max(1, length / pad.len)) |_| try name.print(scratch, "/{s}", .{&pad});
        fixture.session.upgrade_host.folder = try fixture.outside(name.items);
        const folder = upgrade_ops.tryFolder(fixture.session, scratch).?;
        try std.Io.Dir.cwd().createDirPath(std.testing.io, folder);

        // A test whose failure says a great deal, then 80 scenes that look
        // different, each with its two pictures, and a step that changed them all.
        var said: std.ArrayList(u8) = .empty;
        for (0..40) |_| try said.appendSlice(scratch, "the player stays on the ground ");
        var differences: std.ArrayList(upgrade.Difference) = .empty;
        try differences.append(scratch, .{ .severity = .broken, .kind = .@"test", .name = "jumps", .what = said.items });
        var changed: std.ArrayList(upgrade.Change) = .empty;
        for (0..80) |index| {
            const scene = try std.fmt.allocPrint(scratch, "scenes/level_{d:0>2}.json", .{index});
            const picture = try std.fmt.allocPrint(scratch, "{d:0>3}.png", .{index});
            try differences.append(scratch, .{
                .severity = .looks,
                .kind = .picture,
                .name = scene,
                .what = "3.1% of the pixels differ, by 41 at most",
                .old_path = try std.fs.path.join(scratch, &.{ folder, "old", picture }),
                .new_path = try std.fs.path.join(scratch, &.{ folder, "new", picture }),
            });
            try changed.append(scratch, .{ .path = scene, .how = .modified });
        }
        const steps = [_]upgrade.Step{.{ .from = "1.0.0", .to = "1.2.0", .changed = changed.items }};
        // And ten changes the project was kept from, each a long sentence twice.
        const kept: [10]upgrade.Kept = @splat(.{ .name = "slow_doors", .title = "A door opens slowly, and says so before it does", .since = "1.1.0", .now = said.items, .before = said.items });
        const state: upgrade_ops.State = .{ .project = fixture.root, .from = "1.0.0", .to = "1.2.0", .steps = &steps };
        const report: upgrade.Report = .{ .from = "1.0.0", .to = "1.2.0", .differences = differences.items, .steps = &steps, .fixed = changed.items, .kept = &kept };
        for ([_]struct { []const u8, []const u8 }{
            .{ upgrade_ops.state_file, try std.json.Stringify.valueAlloc(scratch, state, .{}) },
            .{ upgrade_ops.report_file, try std.json.Stringify.valueAlloc(scratch, report, .{}) },
        }) |file| {
            const path = try std.fs.path.join(scratch, &.{ folder, file[0] });
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = file[1] });
        }

        const lean = try fixture.call("upgrade_report", "{}");
        errdefer std.debug.print("with a cache folder {d} characters longer\n", .{length});
        try holdsBudget("upgrade_report", lean.text, answer_budget.ceiling);
        const answer = try fixture.json(lean.text);
        try expectEqual(81, integer(answer, "differences"));
        // The worst comes first, and the answer says how to read the rest.
        try expect(contains(lean.text, "\"name\": \"jumps\""));
        try expect(contains(lean.text, "detail: true"));
        if (length <= pad.len) try expectEqual(3, rows(answer.get("report").?.object, "kept").len);

        const whole = try fixture.json((try fixture.call("upgrade_report", "{\"detail\":true}")).text);
        const all = whole.get("report").?.object;
        try expectEqual(81, rows(all, "differences").len);
        try expectEqual(80, rows(all, "fixed").len);
        try expectEqual(10, rows(all, "kept").len);
    }
}

test "check_saves answers what 30 samples lost within the ceiling, the ones that do not load whole first, and all of it on request" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const scratch = fixture.arena();
    // A save of a game that is gone but for its name: 40 entities, each with a
    // component of its own that this one has not, and a scene it has not.
    var entities: std.ArrayList(u8) = .empty;
    for (0..40) |index| try entities.appendSlice(scratch, try std.fmt.allocPrint(scratch, "{s}{{ \"id\": {d}, \"key\": \"\", \"name\": \"Somebody the player met {d}\", \"parent\": null, \"components\": {{ \"Weather{d}\": {{}}, \"Persist\": {{ \"key\": \"\", \"active\": true }} }} }}", .{ if (index == 0) "" else ", ", index + 1, index, index }));
    const whole = "{ \"zigame_save\": 1, \"scene\": \"\", \"variables\": null, \"entities\": [] }";
    const lossy = try std.fmt.allocPrint(scratch, "{{ \"zigame_save\": 1, \"scene\": \"scenes/gone.json\", \"variables\": null, \"entities\": [{s}] }}", .{entities.items});
    const folder = try std.fs.path.join(scratch, &.{ fixture.root, "tests", "saves" });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, folder);
    for (0..30) |index| {
        const path = try std.fs.path.join(scratch, &.{ folder, try std.fmt.allocPrint(scratch, "v{d:0>2}.json", .{index}) });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = if (index % 6 == 5) lossy else whole });
    }

    const lean = try fixture.call("check_saves", "{}");
    try holdsBudget("check_saves", lean.text, answer_budget.ceiling);
    const answer = try fixture.json(lean.text);
    try expectEqual(5, integer(answer, "not_whole"));
    try expect(contains(rows(answer, "samples")[0].object.get("file").?.string, "v05"));
    try expect(contains(lean.text, "`detail` true"));

    const all = try fixture.json((try fixture.call("check_saves", "{\"detail\":true}")).text);
    try expectEqual(30, rows(all, "samples").len);
    try expectEqual(41, rows(rows(all, "samples")[5].object, "lost").len);
    const one = try fixture.json((try fixture.call("check_saves", "{\"name\":\"v05\",\"detail\":true}")).text);
    try expectEqual(1, rows(one, "samples").len);
}

test "limb_stats answers 40 climbers' 160 limbs as a page and a count, and every row through a filter or detail" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    for (0..40) |index| {
        const name = try std.fmt.allocPrint(fixture.arena(), "Climber {d}", .{index + 1});
        _ = try fixture.session.ops().spawn(.{
            .name = name,
            .components_json =
            \\{"Transform":{},"LimbIk":{"limbs":[{"name":"LeftHand","bone":"LeftHand"},{"name":"RightHand","bone":"RightHand"},
            \\ {"name":"LeftFoot","bone":"LeftFoot"},{"name":"RightFoot","bone":"RightFoot"}]}}
            ,
        });
    }
    const lean = try fixture.call("limb_stats", "{}");
    try holdsBudget("limb_stats", lean.text, answer_budget.ceiling);
    const page = try fixture.json(lean.text);
    try expectEqual(@as(i64, 160), integer(page, "total"));
    const shown = rows(page, "limbs");
    try expect(shown.len >= 8 and shown.len < 160);
    try expect(contains(lean.text, "\"next\""));
    try expect(contains(lean.text, "\"limb\":\"LeftHand\""));

    const everything = try fixture.json((try fixture.call("limb_stats", "{\"detail\":true}")).text);
    try expectEqual(@as(usize, 160), rows(everything, "limbs").len);
    try expect(rows(everything, "limbs")[0].object.get("goal") != null);

    // A filter narrows by the entity's name or the limb's.
    const one = try fixture.json((try fixture.call("limb_stats", "{\"filter\":\"climber 17\"}")).text);
    try expectEqual(@as(i64, 4), integer(one, "matched"));
    const feet = try fixture.json((try fixture.call("limb_stats", "{\"filter\":\"foot\"}")).text);
    try expectEqual(@as(i64, 80), integer(feet, "matched"));
}

test "check_creature includes the marks, keeps a short answer and supplies every declared place on request" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const project = &fixture.session.project;
    try project.writeFile("assets/skin.glb", try manyFaces(fixture.arena(), 1, 1));
    try project.writeFile("assets/skin.glb.creature.json",
        \\{"bare":[{"name":"chin","at":[0,0,0],"reach":[0.1,0.1,0.1]}]}
    );
    const lean = try fixture.call("check_creature", "{\"model\":\"assets/skin.glb\"}");
    try expect(!lean.failed and contains(lean.text, "holes"));
    try holdsBudget("check_creature", lean.text, answer_budget.ceiling);
    try expect(project.exists(".zigame/creature/marks.png"));
    const full = try fixture.call("check_creature", "{\"model\":\"assets/skin.glb\",\"detail\":true}");
    const document = try fixture.json(full.text);
    try expectEqual(1, rows(document, "excused").len);
    try expect(rows(document, "questions").len > 10);
    try expect(contains(full.text, "skipped (no fur)"));
}

test "nav_report answers 120 agents who are cut off as a page and a count, and one of them in full" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.session.ops();
    _ = try ops.spawn(.{ .name = "Floor", .components_json = "{\"Transform\":{\"position\":[0,-0.5,0]},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"size\":[20,0.5,20]}}" });
    var last: u64 = 0;
    for (0..120) |index| {
        // Eight sizes: every one walks on a mesh of its own.
        const json = try std.fmt.allocPrint(fixture.arena(), "{{\"Transform\":{{\"position\":[{d},0,{d}]}},\"NavAgent\":{{\"radius\":{d:.2},\"height\":1.8,\"points\":[{{\"position\":[0,0,60]}}]}}}}", .{
            @as(f32, @floatFromInt(index % 12)) * 3 - 16, @as(f32, @floatFromInt(index / 12)) * 3 - 14, 0.3 + @as(f32, @floatFromInt(index % 8)) * 0.05,
        });
        const name = try std.fmt.allocPrint(fixture.arena(), "Lost soul {d}", .{index + 1});
        last = try ops.spawn(.{ .name = name, .components_json = json });
    }
    const lean = try fixture.call("nav_report", "{}");
    try holdsBudget("nav_report", lean.text, answer_budget.ceiling);
    const page = try fixture.json(lean.text);
    const agents = page.get("agents").?.object;
    try expectEqual(@as(i64, 120), integer(agents, "total"));
    try expectEqual(@as(i64, 120), integer(agents, "cut off"));
    try expectEqual(@as(usize, 8), rows(page, "ground").len);
    try expect(contains(lean.text, "\"more\"") and contains(lean.text, "\"next\""));
    // A reason takes long: the first are told theirs, and the others are counted.
    const unexplained = integer(page, "unexplained");
    try expect(unexplained > 0 and unexplained < 120);
    try expect(contains(rows(page, "rows")[0].object.get("why").?.string, "no walkable ground near where it is to go"));

    const one = try fixture.json((try fixture.call("nav_report", try std.fmt.allocPrint(fixture.arena(), "{{\"entity\":{d}}}", .{last}))).text);
    try expect(one.get("unexplained") == null and one.get("next") == null);
    const row = rows(one, "rows")[0].object;
    try std.testing.expectEqualStrings("Lost soul 120", row.get("name").?.string);
    try std.testing.expectEqualStrings("cut off", row.get("state").?.string);
    try expect(contains(row.get("why").?.string, "no walkable ground near where it is to go"));
    // Somebody without the component is told what is missing: in the op's own
    // words, which a test build prints and does not keep.
    @import("../ops/log_buffer.zig").push(.err, "nav_report: the entity has no NavAgent");
    const refused = try fixture.call("nav_report", "{\"entity\":1}");
    try expect(refused.failed and contains(refused.text, "the entity has no NavAgent"));
}

test "ragdoll_stats answers sixty characters as a page and a count, and every row through a filter or detail" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    for (0..60) |index| {
        const name = try std.fmt.allocPrint(fixture.arena(), "Guard {d}", .{index + 1});
        const guard = try fixture.session.ops().spawn(.{ .name = name, .components_json = "{\"Transform\":{},\"CharacterBody\":{}}" });
        _ = try fixture.session.ops().spawn(.{ .name = "Model", .parent = guard, .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"assets/guard.glb\"},\"Ragdoll\":{}}" });
    }
    const lean = try fixture.call("ragdoll_stats", "{}");
    try holdsBudget("ragdoll_stats", lean.text, answer_budget.ceiling);
    const page = try fixture.json(lean.text);
    try expectEqual(@as(i64, 60), integer(page, "total"));
    const shown = rows(page, "ragdolls");
    try expect(shown.len >= 8 and shown.len < 60);
    try expectEqual(@as(i64, @intCast(60 - shown.len)), integer(page, "more"));

    const everything = try fixture.json((try fixture.call("ragdoll_stats", "{\"detail\":true}")).text);
    try expectEqual(@as(usize, 60), rows(everything, "ragdolls").len);
    // A filter narrows by the name of what carries it, too.
    const one = try fixture.json((try fixture.call("ragdoll_stats", "{\"filter\":\"guard 17\"}")).text);
    try expectEqual(@as(i64, 1), integer(one, "matched"));
    try expect(contains((try fixture.call("ragdoll_stats", "{\"filter\":\"guard 17\"}")).text, "does not load"));
}

test "borrow_clips answers two hundred borrowed clips as a page and a count, and every one with detail" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const project = &fixture.session.project;
    try project.writeFile("assets/hero.glb", try figures.heroGlb(fixture.arena()));
    try project.writeFile("assets/stocky.glb", try figures.stockyGlb(fixture.arena()));
    var file: std.Io.Writer.Allocating = .init(fixture.arena());
    try file.writer.writeAll("{\"assets/hero.glb\": {\"clips\": {");
    for (0..200) |index| try file.writer.print("{s}\"Greeting number {d}\": \"Clap\"", .{ if (index > 0) ", " else "", index + 1 });
    try file.writer.writeAll("}}}");
    try project.writeFile("assets/stocky.glb.clips.json", file.written());

    const lean = try fixture.call("borrow_clips", "{\"model\":\"assets/stocky.glb\"}");
    try holdsBudget("borrow_clips", lean.text, answer_budget.ceiling);
    try expect(contains(lean.text, "plays 200 clips of assets/hero.glb"));
    try expect(contains(lean.text, "more (detail lists them)"));
    const everything = try fixture.call("borrow_clips", "{\"model\":\"assets/stocky.glb\",\"detail\":true}");
    try expect(contains(everything.text, "\"Greeting number 200\""));
    try expect(contains(everything.text, "ball_r follows"));
}

test "pose_bones answers a hundred and twenty poses as a page and a count, and every one with detail" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const project = &fixture.session.project;
    try project.writeFile("assets/hero.glb", try figures.heroGlb(fixture.arena()));
    var file: std.Io.Writer.Allocating = .init(fixture.arena());
    try file.writer.writeAll("{\"poses\": {");
    for (0..120) |index| try file.writer.print("{s}\"Guard, sword at angle {d}\": {{\"Head\": [0, {d}, 0]}}", .{ if (index > 0) ", " else "", index + 1, index });
    try file.writer.writeAll("}}");
    try project.writeFile("assets/hero.glb.poses.json", file.written());
    const guard = try fixture.session.ops().spawn(.{ .name = "Guard", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"assets/hero.glb\"}}" });

    const lean = try fixture.call("pose_bones", try std.fmt.allocPrint(fixture.arena(), "{{\"entity\":{d}}}", .{guard}));
    try holdsBudget("pose_bones", lean.text, answer_budget.ceiling);
    try expect(contains(lean.text, "more (detail names them)"));
    const everything = try fixture.call("pose_bones", try std.fmt.allocPrint(fixture.arena(), "{{\"entity\":{d},\"detail\":true}}", .{guard}));
    try expect(contains(everything.text, "\"Guard, sword at angle 120\""));
}

test "blend_shapes answers a face of nine hundred shapes, all it may wear worn, within the ceiling, and every name with detail" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const project = &fixture.session.project;
    try project.writeFile("assets/face.glb", try @import("../assets/face_fixture.zig").glb(fixture.arena(), .{ .shapes = 900, .skinned = false, .detail = 8 }));
    const face = try fixture.session.ops().spawn(.{ .name = "Face", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"assets/face.glb\"}}" });
    var worn: std.Io.Writer.Allocating = .init(fixture.arena());
    try worn.writer.writeByte('{');
    for (1..256) |number| try worn.writer.print("{s}\"Shape{d:0>3}\":0.5", .{ if (number > 1) "," else "", number });
    try worn.writer.writeByte('}');

    const lean = try fixture.call("blend_shapes", try std.fmt.allocPrint(fixture.arena(), "{{\"entity\":{d},\"shapes\":{s}}}", .{ face, worn.written() }));
    try holdsBudget("blend_shapes", lean.text, answer_budget.ceiling);
    try expect(contains(lean.text, "more (detail lists them)"));
    const asked = try fixture.call("blend_shapes", try std.fmt.allocPrint(fixture.arena(), "{{\"entity\":{d},\"only\":true,\"filter\":\"99\"}}", .{face}));
    try expect(contains(asked.text, "Shape899") and !contains(asked.text, "Shape898") and !contains(asked.text, "more ("));
    const everything = try fixture.call("blend_shapes", try std.fmt.allocPrint(fixture.arena(), "{{\"entity\":{d},\"detail\":true}}", .{face}));
    try expect(contains(everything.text, "Shape001") and contains(everything.text, "Shape900"));
}

/// A model of `parts` triangles, each a node with `shapes` shapes of its own, all of
/// them worn half by the file.
fn manyFaces(arena: std.mem.Allocator, parts: usize, shapes: usize) ![]u8 {
    const glb_writer = @import("../assets/glb_writer.zig");
    const names = try arena.alloc([]const u8, shapes);
    for (names, 1..) |*name, number| name.* = try std.fmt.allocPrint(arena, "Shape{d:0>3}", .{number});
    const targets = try arena.alloc(glb_writer.Target, shapes);
    @memset(targets, .{ .positions = &.{ .{ 0, 0, 1 }, .{ 0, 0, 1 }, .{ 0, 0, 1 } } });
    const weights = try arena.alloc(f32, shapes);
    @memset(weights, 0.5);
    const meshes = try arena.alloc(glb_writer.Mesh, parts);
    const nodes = try arena.alloc(glb_writer.Node, parts);
    const roots = try arena.alloc(u32, parts);
    for (meshes, nodes, roots, 0..) |*mesh, *node, *root, index| {
        mesh.* = .{ .primitives = &.{.{ .positions = &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }, .indices = &.{ 0, 1, 2 }, .targets = targets }}, .target_names = names, .weights = weights };
        mesh.primitives = try arena.dupe(glb_writer.Primitive, mesh.primitives);
        node.* = .{ .name = try std.fmt.allocPrint(arena, "Part{d:0>2}", .{index}), .mesh = @intCast(index) };
        root.* = @intCast(index);
    }
    return glb_writer.encode(arena, &.{ .nodes = nodes, .roots = roots, .meshes = meshes });
}

test "render_asset answers sixty parts of a hundred and thirty shapes, all worn, within the ceiling, and every shape with detail" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try fixture.session.project.writeFile("assets/faces.glb", try manyFaces(fixture.arena(), 60, 130));
    const lean = try fixture.call("render_asset", "{\"file\":\"assets/faces.glb\",\"views\":[\"none\"]}");
    try holdsBudget("render_asset", lean.text, answer_budget.ceiling);
    const said = try fixture.json(lean.text);
    const parts = rows(said, "morphs");
    // Each part it tells of says how many it has; what it leaves out is counted.
    try expect(parts.len > 0);
    try expectEqual(@as(i64, 60), @as(i64, @intCast(parts.len)) + integer(said, "more_morphs"));
    for (parts) |part| {
        try expectEqual(@as(i64, 130), integer(part.object, "targets"));
        const worn = rows(part.object, "worn");
        try expectEqual(@as(i64, 130), @as(i64, @intCast(worn.len)) + integer(part.object, "more_worn"));
    }
    try std.testing.expectEqualStrings("Shape001", rows(parts[0].object, "worn")[0].object.get("shape").?.string);
    try expect(contains(lean.text, "detail lists"));
    const everything = try fixture.json((try fixture.call("render_asset", "{\"file\":\"assets/faces.glb\",\"views\":[\"none\"],\"detail\":true}")).text);
    try expectEqual(@as(usize, 60), rows(everything, "morphs").len);
    for (rows(everything, "morphs")) |part| for ([_][]const u8{ "names", "default_weights" }) |list| try expectEqual(@as(usize, 130), rows(part.object, list).len);
}

test "who_is_told and judged_shots answer a match of sixteen within the ceiling, and a longer list on request" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try fixture.session.project.setManifestKey(allocator, "net", "{\"relevance\":30,\"fair_hits\":true}");
    const ops = fixture.session.ops();
    for (0..16) |index| {
        const arena = fixture.arena();
        _ = try ops.spawn(.{
            .name = try std.fmt.allocPrint(arena, "Player number {d}", .{index + 1}),
            .components_json = try std.fmt.allocPrint(arena, "{{\"Transform\":{{\"position\":[{d},0,0]}},\"PlayerSlot\":{{\"slot\":{d}}},\"Replicated\":{{}}}}", .{ index * 12, index + 1 }),
        });
    }
    for (0..60) |index| {
        const arena = fixture.arena();
        _ = try ops.spawn(.{
            .name = try std.fmt.allocPrint(arena, "Treasure chest {d}", .{index + 1}),
            .components_json = try std.fmt.allocPrint(arena, "{{\"Transform\":{{\"position\":[{d},0,3]}},\"Replicated\":{{\"audience\":\"{s}\"}}}}", .{ index * 3, if (index % 2 == 0) "everyone" else "owner" }),
        });
    }
    const lean = try fixture.call("who_is_told", "{}");
    try expect(!lean.failed);
    try holdsBudget("who_is_told", lean.text, answer_budget.ceiling);
    try expect(contains(lean.text, "player 16, Player number 16: told of "));
    try expect(contains(lean.text, " more are kept from someone"));
    const everything = try fixture.call("who_is_told", "{\"max\":500}");
    try expect(everything.text.len > answer_budget.ceiling);
    try expect(contains(everything.text, "Treasure chest 60 ("));
    try expect(!contains(everything.text, " more are kept from someone"));

    const shots = &fixture.session.actions.shots;
    const target = fixture.session.findEntityByName("Player number 9").?;
    const seen = lag_comp.Pose{ .entity = target, .slot = 9, .centre = .{ -1234.5, 10.25, 987.5 }, .rotation = .{ 0, 0, 0, 1 }, .shape = .{ .sphere = 0.5 }, .trigger = false };
    var stood = seen;
    stood.centre[0] = -1230.5;
    for (0..32) |index| shots.note(.{
        .tick = 100_000 + index * 40,
        .slot = 16,
        .kind = .projectile,
        .verdict = .looked_back,
        .target = target,
        .birth = fixture.session.world.entity_table.birth(target),
        .lag = 140,
        .from = .{ -1234.5, 10.25, 987.5 },
        .to = .{ -1234.5, 10.25, 987.5 },
        .then = seen,
        .now = stood,
    });
    const blows = try fixture.call("judged_shots", "{}");
    try expect(!blows.failed);
    try holdsBudget("judged_shots", blows.text, answer_budget.ceiling);
    try expect(contains(blows.text, "Player number 9"));
    try expect((try fixture.call("judged_shots", "{\"max\":32}")).text.len > blows.text.len);
}

/// Six slow scripts on forty entities, four lamps with shadows, twenty crates
/// and a dear texture: more to say than any answer has room for.
fn buildSlowGame(fixture: *frame_report_fixture.Fixture, scratch: std.mem.Allocator) !void {
    for (0..6) |index| {
        const path = try std.fmt.allocPrint(scratch, "scripts/enemies/behaviour_of_the_guard_{d}.lua", .{index});
        const source = try std.fmt.allocPrint(scratch, "function on_update(self, dt)\n  local total = 0\n  for step = 1, {d} do total = total + step end\nend\n", .{20_000 + 5000 * index});
        try fixture.write(path, source);
        for (0..7) |copy| {
            const name = try std.fmt.allocPrint(scratch, "Guard of the northern gate {d}", .{index * 7 + copy});
            _ = try fixture.spawn(name, try std.fmt.allocPrint(scratch, "{{\"Transform\":{{}},\"Script\":{{\"path\":\"{s}\"}}}}", .{path}));
        }
    }
    for (0..4) |index| {
        const name = try std.fmt.allocPrint(scratch, "Street lamp by the harbour {d}", .{index});
        _ = try fixture.spawn(name, "{\"Transform\":{},\"Light\":{\"kind\":\"point\",\"cast_shadows\":true}}");
    }
    for (0..20) |index| {
        const name = try std.fmt.allocPrint(scratch, "Crate in the warehouse {d}", .{index});
        _ = try fixture.spawn(name, "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"}}");
    }
    _ = try fixture.spawn("Floor of the warehouse", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"},\"Material\":{\"base_color_texture\":\"assets/textures/floor_boards.png\"}}");
    try fixture.save();
}

test "get_debug_draw and set_debug_draw answer every layer and every view there is within the ceiling" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    for ([_][2][]const u8{ .{ "get_debug_draw", "{}" }, .{ "set_debug_draw", "{\"only\":[\"all\"],\"view\":\"overdraw\"}" } }) |asked| {
        const lean = try fixture.call(asked[0], asked[1]);
        try holdsBudget(asked[0], lean.text, answer_budget.ceiling);
        const answer = try fixture.json(lean.text);
        try expectEqual(@import("../debug_draw/toggles.zig").layer_count, rows(answer, "layers").len);
        try expectEqual(@import("../debug_draw/views.zig").View.all.len, rows(answer, "views").len);
    }
}

test "get_perf tells a game that stutters so, with the frames it stopped at, and opens one of them" {
    var fixture = try frame_report_fixture.Fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();
    // Slow in every fortieth frame, and in no other.
    try fixture.write("scripts/enemies/behaviour_of_the_guard.lua",
        \\local frame = 0
        \\function on_update(self, dt)
        \\  frame = frame + 1
        \\  if frame % 40 ~= 0 then return end
        \\  local total = 0
        \\  for step = 1, 200000 + frame do total = total + step end
        \\end
        \\
    );
    _ = try fixture.spawn("Guard of the northern gate", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/enemies/behaviour_of_the_guard.lua\"}}");
    const session = fixture.session;
    try session.ops().setPerfSettings("{\"budget_ms\":5}");
    try session.keepFrames();
    fixture.card.session = session;
    try session.ops().setPlayState(.playing);
    try session.ops().step(400);

    const lean = try callOn(session, fixture.root, scratch, "get_perf", "{}");
    errdefer std.debug.print("\nget_perf answered {d} characters:\n{s}\n", .{ lean.text.len, lean.text });
    try holdsBudget("get_perf", lean.text, answer_budget.ceiling);
    const answer = (try std.json.parseFromSliceLeaky(std.json.Value, scratch, lean.text, .{})).object;
    try expect(std.mem.startsWith(u8, answer.get("why").?.string, "It stutters: 10 times in the last "));
    try expect(std.mem.startsWith(u8, answer.get("next").?.string, "Spread what scripts/enemies/behaviour_of_the_guard.lua did in that frame"));
    try expect(!answer.get("over_budget").?.bool);
    const hitches = answer.get("hitches").?.object;
    try expectEqual(10, integer(hitches, "count"));
    // The last was the longest by a hair, and five are enough to open one.
    try expectEqual(5, rows(hitches, "worst_frames").len);
    const whole = (try std.json.parseFromSliceLeaky(std.json.Value, scratch, (try callOn(session, fixture.root, scratch, "get_perf", "{\"detail\":true}")).text, .{})).object;
    try expectEqual(10, rows(whole.get("hitches").?.object, "worst").len);

    const one = try callOn(session, fixture.root, scratch, "get_perf", "{\"frame\":79}");
    try holdsBudget("get_perf", one.text, answer_budget.ceiling);
    const opened = (try std.json.parseFromSliceLeaky(std.json.Value, scratch, one.text, .{})).object;
    try expect(std.mem.startsWith(u8, opened.get("why").?.string, "Frame 79, "));
    try expect(std.mem.indexOf(u8, opened.get("why").?.string, "scripts/enemies/behaviour_of_the_guard.lua on Guard of the northern gate took ") != null);
    try expectEqual(1, rows(opened.get("tables").?.object, "cpu").len);
    try expect(!opened.contains("playing"));
    // One that is not kept is refused with what is. A test build prints an op's
    // error line and does not keep it, so the line that a real build keeps is
    // put there from the same words.
    const line = try std.fmt.allocPrint(scratch, @import("../ops/frame_history_ops.zig").not_kept, .{ 4000, 400 });
    try expect(line.len <= log_buffer.max_line_len);
    log_buffer.push(.err, line);
    const gone = try callOn(session, fixture.root, scratch, "get_perf", "{\"frame\":4000}");
    try expect(gone.failed);
    try expect(contains(gone.text, "frame 4000 is not kept"));
    try expect(contains(gone.text, "in a run"));
}

test "get_perf stays inside its budget with every warning a long play leaves and with many passes: the rest are a count" {
    var fixture = try frame_report_fixture.Fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();
    try buildSlowGame(&fixture, scratch);
    const session = fixture.session;
    fixture.card.session = session;
    fixture.card.small_passes = 20;
    try session.ops().setPlayState(.playing);
    try session.ops().step(120);
    session.perf.warning_count = 0;
    for (0..perf_mod.max_warnings) |index| {
        var warning: perf_mod.Warning = .{ .verdict = .{
            .system = .render,
            .over = 60,
            .window = 60,
            .frame_ms = 21.0 + 1.0 / 3.0,
            .system_ms = 20.0 + 1.0 / 7.0,
            .budget_ms = 16.6,
            .frame = 1000 * (index + 1),
        } };
        warning.setName("The watchtower of the northern gate");
        warning.setDetail("assets/models/buildings/northern_gate/watchtower.glb");
        _ = session.perf.record(warning);
    }

    const lean = try callOn(session, fixture.root, scratch, "get_perf", "{}");
    errdefer std.debug.print("\nget_perf answered {d} characters:\n{s}\n", .{ lean.text.len, lean.text });
    try holdsBudget("get_perf", lean.text, answer_budget.ceiling);
    const answer = (try std.json.parseFromSliceLeaky(std.json.Value, scratch, lean.text, .{})).object;
    try expect(std.mem.startsWith(u8, answer.get("why").?.string, "Too slow: a frame takes "));
    const told = rows(answer, "warnings");
    try expect(told.len > 0);
    try expectEqual(perf_mod.max_warnings, told.len + @as(usize, @intCast(integer(answer, "older_warnings"))));
    try expectEqual(@as(i64, 1000 * perf_mod.max_warnings), integer(told[told.len - 1].object, "frame"));
    // A pass of next to nothing gives way before a finding does.
    try expectEqual(3, rows(answer, "findings").len);
    const passes = rows(answer.get("gpu").?.object, "passes");
    try expect(passes.len >= 3);
    for ([_][]const u8{ "point_shadow", "main", "sun_shadow" }, passes[0..3]) |name, *pass| {
        try std.testing.expectEqualStrings(name, pass.object.get("name").?.string);
    }
    try expectEqual(23, passes.len + @as(usize, @intCast(integer(answer, "cheaper_passes"))));
    // No number has more than four digits behind the point.
    var digits: usize = 0;
    for (lean.text, 0..) |byte, index| {
        digits = if (!std.ascii.isDigit(byte)) @intFromBool(byte == '.' and index > 0 and std.ascii.isDigit(lean.text[index - 1])) else if (digits > 0) digits + 1 else 0;
        try expect(digits <= 5);
    }

    const whole = (try std.json.parseFromSliceLeaky(std.json.Value, scratch, (try callOn(session, fixture.root, scratch, "get_perf", "{\"detail\":true}")).text, .{})).object;
    try expectEqual(perf_mod.max_warnings, rows(whole, "warnings").len);
    try expect(!whole.contains("older_warnings"));
    try expectEqual(23, rows(whole.get("gpu").?.object, "passes").len);
    try expect(!whole.contains("cheaper_passes"));
}

test "get_perf says why it is slow and what to do before any number, inside the budget, with every field it had" {
    var fixture = try frame_report_fixture.Fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();
    try buildSlowGame(&fixture, scratch);
    fixture.card.session = fixture.session;
    try fixture.session.ops().setPlayState(.playing);
    try fixture.session.ops().step(120);

    const lean = try callOn(fixture.session, fixture.root, scratch, "get_perf", "{}");
    errdefer std.debug.print("\nget_perf answered {d} characters:\n{s}\n", .{ lean.text.len, lean.text });
    try expect(!lean.failed);
    try holdsBudget("get_perf", lean.text, answer_budget.ceiling);
    const answer = (try std.json.parseFromSliceLeaky(std.json.Value, scratch, lean.text, .{})).object;
    try expect(std.mem.startsWith(u8, answer.get("why").?.string, "Too slow: a frame takes "));
    try expect(answer.get("next").?.string.len > 20);
    try std.testing.expectEqualStrings("why", answer.keys()[0]);
    try std.testing.expectEqualStrings("next", answer.keys()[1]);
    try expectEqual(3, rows(answer, "findings").len);
    // What it answered before there was a report.
    for ([_][]const u8{
        "budget_ms",             "playing",  "frames",              "ms_per_frame",              "worst_frame_ms",    "last_frame_ms",    "window_frames",
        "over_budget_frames",    "entities", "draw_calls",          "triangles",                 "crowd_meshes",      "crowd_lod_meshes", "crowd_cards",
        "crowd_culled",          "gpu",      "crowd_occluded",      "memory_bytes",              "peak_memory_bytes", "memory",           "systems",
        "allocations_per_frame", "warnings", "memory_budget_bytes", "memory_over_budget_frames",
    }) |field| {
        if (answer.contains(field)) continue;
        std.debug.print("\nget_perf no longer answers \"{s}\"\n", .{field});
        return error.FieldGone;
    }
    try expect(!answer.contains("tables"));
    const whole = (try std.json.parseFromSliceLeaky(std.json.Value, scratch, (try callOn(fixture.session, fixture.root, scratch, "get_perf", "{\"detail\":true}")).text, .{})).object;
    try expect(rows(whole, "findings").len > 3);
    try expect(rows(whole.get("tables").?.object, "cpu").len > 0);
    try fixture.session.ops().setPlayState(.stopped);

    // A run of it: the report alone, and as short.
    defer fixture.card.leave();
    const run = try callOn(fixture.session, fixture.root, scratch, "get_perf", "{\"frames\":70,\"width\":640,\"height\":360}");
    try expect(!run.failed);
    try holdsBudget("get_perf", run.text, answer_budget.ceiling);
    const ran = (try std.json.parseFromSliceLeaky(std.json.Value, scratch, run.text, .{})).object;
    try expectEqual(70, integer(ran, "run_frames"));
    try expectEqual(6, rows(ran, "findings").len);
    try expect(!ran.contains("playing"));
    const refused = try callOn(fixture.session, fixture.root, scratch, "get_perf", "{\"replay\":\"replays/none.replay\"}");
    try expect(refused.failed);
}

/// Nine scripts that each keep what they make, twenty-four pictures and
/// things of forty names: more to say than any answer has room for.
fn buildFullGame(fixture: *frame_report_fixture.Fixture, scratch: std.mem.Allocator) !void {
    for (0..9) |index| {
        const path = try std.fmt.allocPrint(scratch, "scripts/enemies/behaviour_of_the_guard_{d}.lua", .{index});
        const source = try std.fmt.allocPrint(scratch,
            \\function on_update(self, dt)
            \\  self.everything_it_has_seen = self.everything_it_has_seen or {{}}
            \\  for step = 1, {d} do self.everything_it_has_seen[#self.everything_it_has_seen + 1] = {{ x = step, y = step }} end
            \\end
            \\
        , .{80 + index});
        try fixture.write(path, source);
        const name = try std.fmt.allocPrint(scratch, "Guard of the northern gate {d}", .{index});
        _ = try fixture.spawn(name, try std.fmt.allocPrint(scratch, "{{\"Transform\":{{}},\"Script\":{{\"path\":\"{s}\"}}}}", .{path}));
    }
    for (0..24) |index| {
        const name = try std.fmt.allocPrint(scratch, "Floor of the warehouse {d}", .{index});
        const picture = try std.fmt.allocPrint(scratch, "assets/textures/warehouse/floor_boards_of_the_hall_{d}.png", .{index});
        _ = try fixture.spawn(name, try std.fmt.allocPrint(scratch, "{{\"Transform\":{{}},\"MeshRenderer\":{{\"mesh\":\"plane\",\"material\":\"white\"}},\"Material\":{{\"base_color_texture\":\"{s}\"}}}}", .{picture}));
    }
    for (0..40) |index| {
        const name = try std.fmt.allocPrint(scratch, "{c}{c} crate in the warehouse", .{ 'A' + @as(u8, @intCast(index / 8)), 'a' + @as(u8, @intCast(index % 8)) });
        _ = try fixture.spawn(name, "{\"Transform\":{}}");
    }
    try fixture.save();
}

test "get_perf with memory says what holds it and what to do before any number, inside the budget, and all of it on request" {
    var fixture = try frame_report_fixture.Fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();
    try buildFullGame(&fixture, scratch);
    fixture.card.session = fixture.session;
    const session = fixture.session;
    try session.ops().setPlayState(.playing);
    var lean: Reply = undefined;
    // What goes on growing takes three looks to tell.
    for (0..3) |_| {
        try session.ops().step(60);
        fixture.card.spent_ns += 10 * std.time.ns_per_s;
        lean = try callOn(session, fixture.root, scratch, "get_perf", "{\"memory\":true}");
    }
    errdefer std.debug.print("\nget_perf answered {d} characters:\n{s}\n", .{ lean.text.len, lean.text });
    try expect(!lean.failed);
    try holdsBudget("get_perf", lean.text, answer_budget.ceiling);
    const answer = (try std.json.parseFromSliceLeaky(std.json.Value, scratch, lean.text, .{})).object;
    try std.testing.expectEqualStrings("why", answer.keys()[0]);
    try std.testing.expectEqualStrings("next", answer.keys()[1]);
    try expect(std.mem.startsWith(u8, answer.get("why").?.string, "It grew the whole time, by "));
    try expect(contains(answer.get("why").?.string, "The script scripts/enemies/behaviour_of_the_guard_8.lua on Guard of the northern gate 8 keeps "));
    try expect(std.mem.startsWith(u8, answer.get("next").?.string, "If `self.everything_it_has_seen` should have stopped growing by now, take out of it what is not needed any more, in scripts/enemies/behaviour_of_the_guard_8.lua."));
    try expect(answer.get("grew_at_every_look").?.bool and !answer.get("over_budget").?.bool);
    try expect(rows(answer, "kinds").len > 3);
    const told: i64 = @intCast(rows(answer, "files").len);
    try expectEqual(9 + 24, told + integer(answer, "more_files"));

    const whole = (try std.json.parseFromSliceLeaky(std.json.Value, scratch, (try callOn(session, fixture.root, scratch, "get_perf", "{\"memory\":true,\"detail\":true}")).text, .{})).object;
    try expectEqual(9 + 24, rows(whole, "files").len);
    try expect(!whole.contains("more_files"));
    const fresh = (try std.json.parseFromSliceLeaky(std.json.Value, scratch, (try callOn(session, fixture.root, scratch, "get_perf", "{\"memory\":true,\"from_here\":true}")).text, .{})).object;
    try expect(!fresh.contains("compared_over_seconds") and !fresh.contains("grew"));
    try session.ops().setPlayState(.stopped);

    // A run of it is as short.
    defer fixture.card.leave();
    const run = try callOn(session, fixture.root, scratch, "get_perf", "{\"memory\":true,\"frames\":300,\"width\":640,\"height\":360}");
    try expect(!run.failed);
    try holdsBudget("get_perf", run.text, answer_budget.ceiling);
    try expect(contains(run.text, "\"grew_at_every_look\":true"));
    try expect((try callOn(session, fixture.root, scratch, "get_perf", "{\"memory\":true,\"replay\":\"replays/none.replay\"}")).failed);
    log_buffer.push(.err, "perf: at most 36000 frames");
    const long = try callOn(session, fixture.root, scratch, "get_perf", "{\"memory\":true,\"frames\":40000}");
    try expect(long.failed and contains(long.text, "at most 36000 frames"));
}
