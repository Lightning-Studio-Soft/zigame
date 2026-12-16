//! `prompts.json`: what the empty chat offers, and what `check` says about it.
const std = @import("std");
const prompts = @import("prompts.zig");
const templates = @import("templates.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "a prompts file reads back its sentences in order, trimmed" {
    const list = try prompts.parse(allocator,
        \\{ "prompts": ["  Make the player jump higher ", "Add a coin", "Paint the crate wood"] }
    );
    try expectEqual(@as(usize, 3), list.count);
    try expectEqualStrings("Make the player jump higher", list.get(0));
    try expectEqualStrings("Add a coin", list.get(1));
    try expectEqualStrings("Paint the crate wood", list.get(2));
}

test "a prompts file that is not one is no prompts, never an error" {
    for ([_][]const u8{ "", "not json", "[1, 2]", "{\"prompts\": 3}", "{\"prompts\": [1, 2]}" }) |bytes| {
        const list = try prompts.parse(allocator, bytes);
        try expectEqual(@as(usize, 0), list.count);
    }
    // Unknown keys are a later engine's, and harmless.
    const list = try prompts.parse(allocator, "{\"title\": \"Try\", \"prompts\": [\"One\"]}");
    try expectEqual(@as(usize, 1), list.count);
}

test "blank, overlong and surplus prompts are skipped, and check names each" {
    var long: [prompts.max_prompt_bytes + 1]u8 = @splat('a');
    const bytes = try std.fmt.allocPrint(allocator, "{{\"prompts\": [\"one\", \"   \", \"{s}\", \"two\", \"3\", \"4\", \"5\", \"6\", \"seven\"]}}", .{&long});
    defer allocator.free(bytes);

    const list = try prompts.parse(allocator, bytes);
    try expectEqual(prompts.max_prompts, list.count);
    try expectEqualStrings("one", list.get(0));
    try expectEqualStrings("two", list.get(1));
    try expectEqualStrings("6", list.get(prompts.max_prompts - 1));

    var found: [8]prompts.Problem = undefined;
    const count = try prompts.diagnose(allocator, bytes, &found);
    try expectEqual(@as(usize, 3), count);
    try expectEqual(prompts.Problem.Kind.blank, found[0].kind);
    try expectEqual(@as(usize, 1), found[0].index);
    try expectEqual(prompts.Problem.Kind.too_long, found[1].kind);
    try expectEqual(prompts.Problem.Kind.extra, found[2].kind);
    try expectEqual(@as(usize, 8), found[2].index);

    var line: [160]u8 = undefined;
    try expect(std.mem.indexOf(u8, found[1].describe(&line), "longer than") != null);
    try expectEqual(@as(usize, 1), try prompts.diagnose(allocator, "nope", &found));
    try expectEqual(prompts.Problem.Kind.malformed, found[0].kind);
}

// **Every template ships three prompts that are about IT.** The empty chat of a
// fresh project offers them as chips, so a
// template without them opens on a chat with nothing to try — and one with a
// prompt the template cannot honour ("make the player jump higher" on `empty`,
// which has no player) teaches the wrong thing on the first click.
test "every template and example ships three example prompts in its own prompts.json" {
    for (templates.all ++ templates.examples) |template| {
        const bytes = fileOf(&template, prompts.file_name) orelse {
            std.debug.print("template {s} ships no {s}\n", .{ template.name, prompts.file_name });
            return error.MissingPrompts;
        };
        const list = try prompts.parse(allocator, bytes);
        if (list.count != prompts.template_count) {
            std.debug.print("template {s}: {d} prompts, want {d}\n", .{ template.name, list.count, prompts.template_count });
            return error.WrongPromptCount;
        }
        var found: [4]prompts.Problem = undefined;
        try expectEqual(@as(usize, 0), try prompts.diagnose(allocator, bytes, &found));
        for (0..list.count) |index| {
            const text = list.get(index);
            // A sentence a person would type: a capital, no trailing stop, no
            // newline (a chip wraps; it does not honour one).
            try expect(std.ascii.isUpper(text[0]));
            try expect(text[text.len - 1] != '.');
            try expect(std.mem.indexOfScalar(u8, text, '\n') == null);
            // Three DIFFERENT suggestions.
            for (0..index) |other| try expect(!std.mem.eql(u8, text, list.get(other)));
        }
    }
    // The ones that name a thing name one the template has.
    try expect(mentions(templates.find("platformer").?, "jump"));
    try expect(mentions(templates.find("top_down_2d").?, "enem"));
    try expect(mentions(templates.find("sandbox3d").?, "sphere"));
    // `empty` has nothing in it yet: a prompt may MAKE a player, never assume one.
    try expect(!mentions(templates.find("empty").?, "the player"));
}

fn fileOf(template: *const templates.Template, path: []const u8) ?[]const u8 {
    for (template.files) |file| {
        if (std.mem.eql(u8, file.path, path)) return file.contents;
    }
    return null;
}

/// Whether any of the template's prompts contains `word` (case-insensitive).
fn mentions(template: *const templates.Template, word: []const u8) bool {
    const bytes = fileOf(template, prompts.file_name) orelse return false;
    const list = prompts.parse(allocator, bytes) catch return false;
    for (0..list.count) |index| {
        if (std.ascii.findIgnoreCase(list.get(index), word) != null) return true;
    }
    return false;
}

// Runs 8 and 9: a fighting game grown from `platformer_game` still offered
// "Add a fourth level with two moving platforms after The Guard". Its
// prompts.json was the template's, untouched, and the game no longer opened on
// the template's scene.
test "a template's three in a game that has become something else are not offered, and check asks for three about the game" {
    const project_mod = @import("project.zig");
    const validate = @import("validate.zig");
    const registry_mod = @import("../ecs/component_registry.zig");
    const components = @import("../components/mod.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "Afterimage" });
    defer allocator.free(root);
    var project = try project_mod.Project.createWithOptions(allocator, root, "platformer_game", "Afterimage", .{ .git = false });
    defer project.deinit();
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    const outgrown = "still the platformer_game template's suggestions, but this game opens on scenes/fight.json";
    // Fresh, it is the template: its three are offered and nothing is said.
    const fresh = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, fresh);
    try expect(!saysAbout(fresh, prompts.file_name, "template's suggestions"));
    const shipped = try project.readFile(allocator, prompts.file_name, prompts.max_file_bytes);
    defer allocator.free(shipped);
    const held = try prompts.parse(allocator, shipped);
    try expect(try templates.outgrownPrompts(allocator, &held, project.defaultScenePath()) == null);

    // The game now opens on its fight: the platformer's three are about a game it is not.
    const main_scene = try project.readFile(allocator, templates.template_scene, 1 << 20);
    defer allocator.free(main_scene);
    try project.writeFile("scenes/fight.json", main_scene);
    const manifest = try project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest);
    const moved = try std.mem.replaceOwned(u8, allocator, manifest, "\"default_scene\": \"scenes/main.json\"", "\"default_scene\": \"scenes/fight.json\"");
    defer allocator.free(moved);
    try expect(!std.mem.eql(u8, manifest, moved));
    try project.writeFile("project.json", moved);
    try project.reloadManifest(allocator);
    const fight = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, fight);
    try expect(saysAbout(fight, prompts.file_name, outgrown));
    try expect((try templates.outgrownPrompts(allocator, &held, project.defaultScenePath())).? == templates.find("platformer_game").?);

    // Three the game wrote itself are its own, wherever it opens.
    try project.writeFile(prompts.file_name, "{\"prompts\": [\"Give Rei a rising uppercut on 623H\"]}");
    const own = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, own);
    try expect(!saysAbout(own, prompts.file_name, "template's suggestions"));
}

fn saysAbout(diagnostics: anytype, path: []const u8, fragment: []const u8) bool {
    for (diagnostics) |diagnostic| {
        const at = diagnostic.path orelse continue;
        if (!std.mem.eql(u8, at, path)) continue;
        if (std.mem.indexOf(u8, diagnostic.message, fragment) != null) return true;
    }
    return false;
}
