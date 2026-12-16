//! `assets/credits.zig`: the licence names people type, `credits.json` round
//! trips and refuses what it does not understand, a file's record beats its
//! folder's, `CREDITS.md` says what a licence asks for, and `zigame check`
//! warns about a licence that needs attribution and has none.
const std = @import("std");
const credits_mod = @import("credits.zig");
const project_mod = @import("../project/project.zig");
const validate = @import("../project/validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Credits = credits_mod.Credits;

test "a licence is found by its id and by the spellings people type" {
    const cases = [_]struct { text: []const u8, id: []const u8 }{
        .{ .text = "CC0-1.0", .id = "CC0-1.0" },
        .{ .text = "CC0", .id = "CC0-1.0" },
        .{ .text = "cc0 1.0", .id = "CC0-1.0" },
        .{ .text = "Creative Commons Zero", .id = "CC0-1.0" },
        .{ .text = "CC-BY 4.0", .id = "CC-BY-4.0" },
        .{ .text = "CC BY 4.0", .id = "CC-BY-4.0" },
        .{ .text = "cc-by-3.0", .id = "CC-BY-3.0" },
        .{ .text = "CC BY-SA 4.0", .id = "CC-BY-SA-4.0" },
        .{ .text = "OFL", .id = "OFL-1.1" },
        .{ .text = "SIL Open Font License", .id = "OFL-1.1" },
        .{ .text = "mit", .id = "MIT" },
        .{ .text = "Public Domain", .id = "public-domain" },
        .{ .text = "own work", .id = "own" },
    };
    for (cases) |case| {
        const found = credits_mod.findLicense(case.text) orelse {
            std.debug.print("\n\"{s}\" named no licence\n", .{case.text});
            return error.TestExpectedEqual;
        };
        try expectEqualStrings(case.id, found.id);
    }
    // An unversioned CC-BY could be 2.0, 3.0 or 4.0, each with its own terms:
    // asking beats guessing. And a licence zigame does not list is `custom`.
    try expect(credits_mod.findLicense("CC-BY") == null);
    try expect(credits_mod.findLicense("GPL-3.0") == null);
    try expect(credits_mod.findLicense("") == null);
}

test "what a licence asks for: attribution, money, sharing alike" {
    try expect(!credits_mod.findLicense("CC0").?.attribution);
    try expect(credits_mod.findLicense("CC-BY-4.0").?.attribution);
    try expect(credits_mod.findLicense("OFL").?.attribution);
    try expect(!credits_mod.findLicense("CC-BY-NC-4.0").?.commercial);
    try expect(credits_mod.findLicense("CC-BY-SA-4.0").?.share_alike);
}

fn parseOk(json: []const u8) !Credits {
    var diag = credits_mod.Diag{};
    return credits_mod.parse(allocator, json, &diag) catch |err| {
        std.debug.print("unexpected parse failure: {s}: {s}\n", .{ @errorName(err), diag.message() });
        return err;
    };
}

fn expectRefused(json: []const u8, needle: []const u8) !void {
    var diag = credits_mod.Diag{};
    if (credits_mod.parse(allocator, json, &diag)) |parsed| {
        var owned = parsed;
        owned.deinit();
        std.debug.print("\naccepted: {s}\n", .{json});
        return error.TestExpectedError;
    } else |_| {}
    if (std.mem.indexOf(u8, diag.message(), needle) == null) {
        std.debug.print("\n\"{s}\" does not say \"{s}\"\n", .{ diag.message(), needle });
        return error.TestExpectedEqual;
    }
}

test "credits.json round-trips, in path order, with the licence stored by its id" {
    var credits = try parseOk(
        \\{"credits": [
        \\  {"path": "assets/models/fox.glb", "author": "PixelMannen", "license": "CC BY 4.0", "source": "https://example.org/fox"},
        \\  {"path": "kenney_platformer-kit/", "title": "Platformer Kit", "author": "Kenney", "license": "cc0"}
        \\]}
    );
    defer credits.deinit();
    try expectEqual(@as(usize, 2), credits.entries.items.len);
    // `assets/` is added, the order is by path, the licence is its id.
    try expectEqualStrings("assets/kenney_platformer-kit/", credits.entries.items[0].path);
    try expectEqualStrings("CC0-1.0", credits.entries.items[0].license);
    try expectEqualStrings("CC-BY-4.0", credits.entries.items[1].license);

    const json = try credits.encode(allocator);
    defer allocator.free(json);
    var again = try parseOk(json);
    defer again.deinit();
    const second = try again.encode(allocator);
    defer allocator.free(second);
    try expectEqualStrings(json, second);
    // Empty fields are not written.
    try expect(std.mem.indexOf(u8, json, "\"attribution\"") == null);
}

test "credits.json refuses an unknown key, a stranger's path, an unknown licence and a record twice" {
    try expectRefused("{\"credits\":[{\"path\":\"assets/x.png\",\"licence\":\"CC0\"}]}", "unknown key \"licence\"");
    try expectRefused("{\"credits\":[{\"path\":\"../secret.png\"}]}", "not a path under assets/");
    try expectRefused("{\"credits\":[{\"path\":\"assets/../../x\"}]}", "not a path under assets/");
    try expectRefused("{\"credits\":[{\"path\":\"C:/x.png\"}]}", "not a path under assets/");
    try expectRefused("{\"credits\":[{\"path\":\"assets/x.png\",\"license\":\"GPL-3.0\"}]}", "not a licence zigame knows");
    try expectRefused("{\"credits\":[{\"path\":\"assets/x.png\"},{\"path\":\"x.png\"}]}", "recorded twice");
    try expectRefused("{\"credits\":[{\"author\":\"Kenney\"}]}", "no path");
    try expectRefused("{\"credits\":[{\"path\":\"assets/x.png\",\"author\":\"two\\nlines\"}]}", "control character");
    try expectRefused("{\"credit\":[]}", "unknown key \"credit\"");
    try expectRefused("[1,2]", "expected a JSON object");
}

test "a file's own record beats its folder's, and the deepest folder wins" {
    var credits = Credits.init(allocator);
    defer credits.deinit();
    var diag = credits_mod.Diag{};
    try credits.set(.{ .path = "assets/kit/", .license = "CC0" }, &diag);
    try credits.set(.{ .path = "assets/kit/Textures/", .license = "CC-BY-4.0", .author = "Someone" }, &diag);
    try credits.set(.{ .path = "assets/kit/hero.glb", .license = "own" }, &diag);

    try expectEqualStrings("CC0-1.0", credits.covering("assets/kit/block.glb").?.license);
    try expectEqualStrings("CC-BY-4.0", credits.covering("assets/kit/Textures/colormap.png").?.license);
    try expectEqualStrings("own", credits.covering("assets/kit/hero.glb").?.license);
    try expect(credits.covering("assets/models/other.glb") == null);
    // `assets/kit` (no slash) is a different folder from `assets/kitchen/`.
    try expect(credits.covering("assets/kitchen/pan.glb") == null);

    // Setting a path again replaces its record; removing takes it away.
    try credits.set(.{ .path = "assets/kit/", .license = "CC-BY-3.0", .author = "Kenney" }, &diag);
    try expectEqual(@as(usize, 3), credits.entries.items.len);
    try expectEqualStrings("CC-BY-3.0", credits.covering("assets/kit/block.glb").?.license);
    try expect(credits.remove("kit/hero.glb"));
    try expect(!credits.remove("kit/hero.glb"));
    try expectEqualStrings("CC-BY-3.0", credits.covering("assets/kit/hero.glb").?.license);
}

test "a licence that asks for credit, with none given, lacks attribution" {
    const Entry = credits_mod.Entry;
    try expect((Entry{ .path = "assets/a.glb", .license = "CC-BY-4.0" }).lacksAttribution());
    try expect(!(Entry{ .path = "assets/a.glb", .license = "CC-BY-4.0", .author = "Someone" }).lacksAttribution());
    try expect(!(Entry{ .path = "assets/a.glb", .license = "CC-BY-4.0", .attribution = "\"A\" by B" }).lacksAttribution());
    try expect(!(Entry{ .path = "assets/a.glb", .license = "CC0-1.0" }).lacksAttribution());
    try expect(!(Entry{ .path = "assets/a.glb" }).lacksAttribution());
    // Custom terms are only known from the attribution text.
    try expect((Entry{ .path = "assets/a.glb", .license = "custom", .author = "Someone" }).lacksAttribution());
    try expect(!(Entry{ .path = "assets/a.glb", .license = "custom", .attribution = "Used with permission" }).lacksAttribution());
}

test "CREDITS.md names the files, the author, the source, the licence's link and the attribution" {
    var credits = Credits.init(allocator);
    defer credits.deinit();
    var diag = credits_mod.Diag{};
    try credits.set(.{ .path = "assets/kenney/", .title = "Platformer Kit", .author = "Kenney", .source = "https://kenney.nl/assets/platformer-kit", .license = "CC0" }, &diag);
    try credits.set(.{ .path = "assets/models/fox.glb", .author = "PixelMannen, tomkranis", .license = "CC-BY-4.0", .attribution = "\"Fox\" by PixelMannen and tomkranis, CC BY 4.0" }, &diag);
    const markdown = try credits.renderMarkdown(allocator, "Fox Hop");
    defer allocator.free(markdown);
    const expected = [_][]const u8{
        credits_mod.markdown_banner,
        "# Credits",
        "Fox Hop uses the work of these people",
        "## Platformer Kit",
        "- Files: every file under `assets/kenney/`",
        "- By: Kenney",
        "- Source: https://kenney.nl/assets/platformer-kit",
        "https://creativecommons.org/publicdomain/zero/1.0/",
        "## fox.glb",
        "- File: `assets/models/fox.glb`",
        "Creative Commons Attribution 4.0 (CC-BY-4.0) — https://creativecommons.org/licenses/by/4.0/",
        "- Attribution: \"Fox\" by PixelMannen and tomkranis, CC BY 4.0",
    };
    for (expected) |line| {
        if (std.mem.indexOf(u8, markdown, line) == null) {
            std.debug.print("\nCREDITS.md lacks \"{s}\":\n{s}\n", .{ line, markdown });
            return error.TestExpectedEqual;
        }
    }
}

test "a kit's licence file names its licence, and two licences name none" {
    const kenney =
        \\    Platformer Kit (4.0)
        \\    Created/distributed by Kenney (www.kenney.nl)
        \\    License: (Creative Commons Zero, CC0)
        \\    http://creativecommons.org/publicdomain/zero/1.0/
        \\    Support by crediting 'Kenney' or 'www.kenney.nl' (this is not a requirement)
    ;
    try expectEqualStrings("CC0-1.0", credits_mod.detectLicense(kenney).?.id);
    try expectEqualStrings("CC-BY-4.0", credits_mod.detectLicense("Licensed under https://creativecommons.org/licenses/by/4.0/").?.id);
    try expectEqualStrings("OFL-1.1", credits_mod.detectLicense("This Font Software is licensed under the SIL Open Font License, Version 1.1.").?.id);
    try expect(credits_mod.detectLicense("CC0 for the models, https://creativecommons.org/licenses/by/4.0/ for the music") == null);
    try expect(credits_mod.detectLicense("All rights reserved.") == null);

    try expect(credits_mod.isLicenseFileName("License.txt"));
    try expect(credits_mod.isLicenseFileName("LICENSE"));
    try expect(credits_mod.isLicenseFileName("licence.md"));
    try expect(!credits_mod.isLicenseFileName("License.png"));
    try expect(!credits_mod.isLicenseFileName("readme.txt"));
}

// ─── On a project ────────────────────────────────────────────────────────────

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    project: project_mod.Project,

    fn init() !Sandbox {
        var host: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .project = undefined };
        errdefer host.tmp.cleanup();
        const length = try host.tmp.dir.realPath(std.testing.io, &host.buffer);
        host.project = try project_mod.Project.createWithOptions(allocator, host.buffer[0..length], "empty", "CreditTest", .{ .git = false });
        return host;
    }

    fn deinit(self: *Sandbox) void {
        self.project.deinit();
        self.tmp.cleanup();
    }

    fn check(self: *Sandbox) ![]validate.Diagnostic {
        var registry = registry_mod.ComponentRegistry.init(allocator);
        defer registry.deinit();
        try components.registerBuiltins(&registry);
        return validate.validateProject(allocator, &self.project, &registry);
    }
};

fn findDiagnostic(diagnostics: []const validate.Diagnostic, path: []const u8, needle: []const u8) ?validate.Diagnostic {
    for (diagnostics) |diagnostic| {
        const at = diagnostic.path orelse continue;
        if (!std.mem.eql(u8, at, path)) continue;
        if (std.mem.indexOf(u8, diagnostic.message, needle) != null) return diagnostic;
    }
    return null;
}

test "write keeps credits.json and CREDITS.md together, and an empty record removes both" {
    var host = try Sandbox.init();
    defer host.deinit();
    var credits = Credits.init(allocator);
    defer credits.deinit();
    var diag = credits_mod.Diag{};
    try credits.set(.{ .path = "assets/kit/", .author = "Kenney", .license = "CC0" }, &diag);
    try credits_mod.write(allocator, &host.project, &credits);
    try expect(host.project.exists(credits_mod.file_name));
    try expect(host.project.exists(credits_mod.markdown_name));

    var read_back = try credits_mod.read(allocator, &host.project, &diag);
    defer read_back.deinit();
    try expectEqualStrings("CC0-1.0", read_back.covering("assets/kit/a.glb").?.license);

    _ = credits.remove("assets/kit/");
    try credits_mod.write(allocator, &host.project, &credits);
    try expect(!host.project.exists(credits_mod.file_name));
    try expect(!host.project.exists(credits_mod.markdown_name));
}

test "check warns about a licence that needs attribution and has none recorded" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("assets/models/fox.glb", "stand-in");
    try host.project.writeFile("assets/music/theme.ogg", "stand-in");
    try host.project.writeFile("assets/kit/block.glb", "stand-in");
    var credits = Credits.init(allocator);
    defer credits.deinit();
    var diag = credits_mod.Diag{};
    try credits.set(.{ .path = "assets/models/fox.glb", .license = "CC-BY-4.0", .source = "https://example.org/fox" }, &diag);
    try credits.set(.{ .path = "assets/music/theme.ogg", .license = "CC-BY-NC-4.0", .author = "A Composer" }, &diag);
    try credits.set(.{ .path = "assets/kit/", .license = "CC0", .author = "Kenney" }, &diag);
    try credits.set(.{ .path = "assets/gone.png", .license = "CC0" }, &diag);
    try credits_mod.write(allocator, &host.project, &credits);

    const diagnostics = try host.check();
    defer validate.freeDiagnostics(allocator, diagnostics);
    const missing = findDiagnostic(diagnostics, credits_mod.file_name, "assets/models/fox.glb is CC-BY-4.0, which needs attribution") orelse {
        for (diagnostics) |diagnostic| std.debug.print("  {s}: {s}\n", .{ diagnostic.path orelse "-", diagnostic.message });
        return error.TestExpectedEqual;
    };
    try expectEqual(validate.Severity.warn, missing.severity);
    try expect(findDiagnostic(diagnostics, credits_mod.file_name, "non-commercial") != null);
    try expect(findDiagnostic(diagnostics, credits_mod.file_name, "assets/gone.png is credited but not in the project") != null);
    // The kit is credited properly: nothing about it.
    try expect(findDiagnostic(diagnostics, credits_mod.file_name, "assets/kit/") == null);
    // CREDITS.md is what credits.json generates: nothing about it either.
    try expect(findDiagnostic(diagnostics, credits_mod.markdown_name, "") == null);

    // A hand edit to credits.json leaves CREDITS.md stale; a broken one is an error.
    try host.project.writeFile(credits_mod.file_name, "{\"credits\":[{\"path\":\"assets/kit/\",\"license\":\"CC0\",\"author\":\"Kenney (www.kenney.nl)\"}]}");
    const stale = try host.check();
    defer validate.freeDiagnostics(allocator, stale);
    try expect(findDiagnostic(stale, credits_mod.markdown_name, "out of date") != null);
    try host.project.writeFile(credits_mod.file_name, "{\"credits\":[{\"path\":\"assets/kit/\",\"licence\":\"CC0\"}]}");
    const broken = try host.check();
    defer validate.freeDiagnostics(allocator, broken);
    const refused = findDiagnostic(broken, credits_mod.file_name, "unknown key \"licence\"").?;
    try expectEqual(validate.Severity.err, refused.severity);
}

test "adversarial-b3: credits.parse refuses inputs larger than max_bytes at the door" {
    const oversized = try allocator.alloc(u8, credits_mod.max_bytes + 64);
    defer allocator.free(oversized);
    @memset(oversized, ' ');
    const prefix = "{\"credits\":[]}";
    @memcpy(oversized[0..prefix.len], prefix);
    var diag = credits_mod.Diag{};
    try std.testing.expectError(error.InvalidJson, credits_mod.parse(allocator, oversized, &diag));
}
