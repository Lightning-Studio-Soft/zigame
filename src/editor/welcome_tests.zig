//! The welcome sheet's state machine, driven with no window: opening a folder,
//! creating a project from a template, and the two pure name helpers.
const std = @import("std");
const welcome = @import("welcome.zig");
const recent = @import("recent.zig");
const templates = @import("../project/templates.zig");
const manifest_mod = @import("../project/manifest.zig");
const project_mod = @import("../project/project.zig");
const validate = @import("../project/validate.zig");
const fields_registry = @import("../scripting/fields_registry.zig");
const ds = @import("dvui_ds");

const testing = std.testing;
const Welcome = welcome.Welcome;

/// A temp directory plus its absolute path (as in `project_tests.zig`).
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        sandbox.len = try sandbox.tmp.dir.realPath(std.testing.io, &sandbox.buffer);
        return sandbox;
    }

    fn path(self: *const Sandbox) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }
};

/// A sheet that never touches the user's real recent list or git.
fn sheet() Welcome {
    var made = Welcome.init(testing.allocator, std.testing.io, .{ .create = .{ .git = false } });
    // `init` reads the developer's own recent file; the state-machine tests must
    // not depend on it.
    made.recent.deinit();
    made.recent = recent.List.init(testing.allocator);
    made.reload();
    return made;
}

fn typeInto(buffer: []u8, text: []const u8) void {
    @memset(buffer, 0);
    @memcpy(buffer[0..text.len], text);
}

test "Create makes the project from the picked template and opens it" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    var pane = sheet();
    defer pane.deinit();
    typeInto(&pane.name_buffer, "My First Game");
    typeInto(&pane.location_buffer, sandbox.path());
    for (templates.all, 0..) |template, index| {
        if (std.mem.eql(u8, template.name, "empty")) pane.selectTemplate(index);
    }
    try testing.expectEqualStrings("empty", pane.templateName());

    pane.createProject();
    try testing.expectEqual(@as(?welcome.Status, null), pane.status);
    const opened = pane.takeOpened() orelse return error.NothingOpened;
    try testing.expect(std.mem.endsWith(u8, opened, "My-First-Game"));
    try testing.expect(welcome.isProject(testing.allocator, std.testing.io, opened));
    try testing.expectEqual(@as(?[]const u8, null), pane.takeOpened());

    // The manifest keeps the typed name, not the folder name.
    const manifest_path = try std.fs.path.join(testing.allocator, &.{ opened, manifest_mod.file_name });
    defer testing.allocator.free(manifest_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, manifest_path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(bytes);
    var parsed = try manifest_mod.parse(testing.allocator, bytes);
    defer parsed.deinit();
    try testing.expectEqualStrings("My First Game", parsed.value.name);
}

test "Create refuses an empty name, an empty location and an occupied folder" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    var pane = sheet();
    defer pane.deinit();
    typeInto(&pane.location_buffer, sandbox.path());
    pane.createProject();
    try testing.expect(pane.status.?.is_error);
    try testing.expectEqual(@as(?[]const u8, null), pane.opened);

    typeInto(&pane.name_buffer, "Twice");
    typeInto(&pane.location_buffer, "");
    pane.createProject();
    try testing.expect(pane.status.?.is_error);
    try testing.expectEqual(@as(?[]const u8, null), pane.opened);

    typeInto(&pane.location_buffer, sandbox.path());
    pane.createProject();
    try testing.expect(pane.takeOpened() != null);
    pane.createProject();
    try testing.expect(pane.status.?.is_error);
    try testing.expect(std.mem.indexOf(u8, pane.status.?.text, "already holds a project") != null);
    try testing.expectEqual(@as(?[]const u8, null), pane.opened);
}

test "Open reports a blank field, a missing folder and a folder that is not a project" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    var pane = sheet();
    defer pane.deinit();

    pane.openPath("   ");
    try testing.expect(pane.status.?.is_error);

    const missing = try std.fs.path.join(testing.allocator, &.{ sandbox.path(), "nope" });
    defer testing.allocator.free(missing);
    pane.openPath(missing);
    try testing.expect(std.mem.indexOf(u8, pane.status.?.text, "No such folder") != null);
    try testing.expectEqual(@as(?[]const u8, null), pane.opened);

    pane.openPath(sandbox.path());
    try testing.expect(std.mem.indexOf(u8, pane.status.?.text, "not a zigame project") != null);
    try testing.expectEqual(@as(?[]const u8, null), pane.opened);

    // A real project opens, quotes and stray spaces and all.
    typeInto(&pane.name_buffer, "Openable");
    typeInto(&pane.location_buffer, sandbox.path());
    pane.createProject();
    const created = pane.takeOpened().?;
    const quoted = try std.fmt.allocPrint(testing.allocator, "  \"{s}\"  ", .{created});
    defer testing.allocator.free(quoted);
    pane.openPath(quoted);
    try testing.expectEqualStrings(created, pane.takeOpened().?);
}

test "a recent row opens its project and a vanished one says so" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    var pane = sheet();
    defer pane.deinit();
    typeInto(&pane.name_buffer, "Listed");
    typeInto(&pane.location_buffer, sandbox.path());
    pane.createProject();
    const created = pane.takeOpened().?;

    try pane.recent.touch(.{ .path = "/definitely/not/here", .name = "Gone", .opened_at = 1 });
    try pane.recent.touch(.{ .path = created, .name = "Listed", .opened_at = 2 });
    pane.reload();

    pane.openRecent(0);
    try testing.expectEqualStrings(created, pane.takeOpened().?);
    pane.openRecent(1);
    try testing.expectEqual(@as(?[]const u8, null), pane.opened);
    try testing.expect(pane.status.?.is_error);
    pane.openRecent(99); // out of range: nothing happens
    try testing.expectEqual(@as(?[]const u8, null), pane.opened);
}

test "Open a copy makes a fresh project from the example in the picked folder, and never touches one that is there" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    var pane = sheet();
    defer pane.deinit();
    typeInto(&pane.location_buffer, sandbox.path());
    const forest = templates.findExample("mushroom_forest").?;
    const index = try exampleIndex("mushroom_forest");

    pane.openExample(index);
    try testing.expectEqual(@as(?welcome.Status, null), pane.status);
    const first = pane.takeOpened() orelse return error.NothingOpened;
    try testing.expect(std.mem.endsWith(u8, first, "Mushroom-Forest"));
    {
        var project = try project_mod.Project.open(testing.allocator, first);
        defer project.deinit();
        try testing.expectEqualStrings("Mushroom Forest", project.manifest().name);
        // The copy is the example, byte for byte…
        const scene = try project.readFile(testing.allocator, "scenes/main.json", 1 << 20);
        defer testing.allocator.free(scene);
        try testing.expectEqualSlices(u8, templates.sceneOf(forest).?, scene);
        // …and passes `check` as it lands — with the registry `check` uses,
        // which knows the Script fields its packages declare.
        var fields: fields_registry.FieldsRegistry = undefined;
        try fields.init(testing.allocator, first);
        defer fields.deinit();
        const diagnostics = try validate.validateProject(testing.allocator, &project, &fields.registry);
        defer validate.freeDiagnostics(testing.allocator, diagnostics);
        for (diagnostics) |diagnostic| std.debug.print("unexpected: {s}\n", .{diagnostic.message});
        try testing.expectEqual(@as(usize, 0), diagnostics.len);
        // The person changes their copy.
        try project.writeFile("scenes/main.json", "{\"zigame_scene\": 1, \"entities\": []}");
    }

    // A second press makes a second, PRISTINE copy beside it: the example is
    // what the binary carries, not the copy somebody edited.
    pane.openExample(index);
    const second = pane.takeOpened() orelse return error.NothingOpened;
    try testing.expect(std.mem.endsWith(u8, second, "Mushroom-Forest-2"));
    {
        var project = try project_mod.Project.open(testing.allocator, second);
        defer project.deinit();
        try testing.expectEqualStrings("Mushroom Forest 2", project.manifest().name);
        const scene = try project.readFile(testing.allocator, "scenes/main.json", 1 << 20);
        defer testing.allocator.free(scene);
        try testing.expectEqualSlices(u8, templates.sceneOf(forest).?, scene);
    }
    {
        var project = try project_mod.Project.open(testing.allocator, first);
        defer project.deinit();
        const edited = try project.readFile(testing.allocator, "scenes/main.json", 1 << 20);
        defer testing.allocator.free(edited);
        try testing.expectEqualStrings("{\"zigame_scene\": 1, \"entities\": []}", edited);
    }

    // A folder that is already there — a project or not — is never written into.
    const squatter = try std.fs.path.join(testing.allocator, &.{ sandbox.path(), "Sky-Climb" });
    defer testing.allocator.free(squatter);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, squatter);
    const note = try std.fs.path.join(testing.allocator, &.{ squatter, "notes.txt" });
    defer testing.allocator.free(note);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = note, .data = "mine" });
    pane.openExample(try exampleIndex("sky_climb"));
    const climb = pane.takeOpened() orelse return error.NothingOpened;
    try testing.expect(std.mem.endsWith(u8, climb, "Sky-Climb-2"));
    try testing.expect(!welcome.isProject(testing.allocator, std.testing.io, squatter));
}

test "Open a copy needs a folder to copy into, and ignores an example it does not have" {
    var pane = sheet();
    defer pane.deinit();
    typeInto(&pane.location_buffer, "");
    pane.openExample(0);
    try testing.expect(pane.status.?.is_error);
    try testing.expect(std.mem.indexOf(u8, pane.status.?.text, "Location") != null);
    try testing.expectEqual(@as(?[]const u8, null), pane.opened);
    pane.status = null;
    pane.openExample(templates.examples.len + 1);
    try testing.expectEqual(@as(?welcome.Status, null), pane.status);
    try testing.expectEqual(@as(?[]const u8, null), pane.opened);
}

test "every example card fits the card's buffers and names a template that ships" {
    for (templates.examples) |example| {
        try testing.expect(example.description.len > 0);
        try testing.expect(std.mem.indexOfScalar(u8, example.description, '\n') == null);
        try testing.expect(templates.find(example.based_on) != null);
        var buffer: [64]u8 = undefined;
        try testing.expect(welcome.prettyTemplateName(&buffer, example.name).len > 0);
        try testing.expect("Grown from ".len + example.based_on.len < 96);
    }
}

test "the Examples card: a real click on Open a copy opens a fresh copy, and the sheet lints clean at 1.0 and 1.75" {
    const ui_dump = @import("ui_dump.zig");
    const harness_mod = @import("pane_test_harness.zig");
    const dvui = @import("dvui");
    for (ui_dump.scales) |scale| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        const width: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_width)) * scale));
        const height: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_height)) * scale));
        var harness = try harness_mod.openShared(testing.allocator, width, height);
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var scene = ui_dump.WelcomeScene.init(testing.allocator);
        defer scene.deinit();
        try harness.settle(&scene, ui_dump.Run.settle_frames);

        {
            var dump = try ui_dump.captureUi(testing.allocator, &harness, &scene, .{ .pane = .welcome, .scale = scale });
            defer dump.deinit();
            var findings = try dump.lint(testing.allocator, .{});
            defer findings.deinit();
            for (findings.items) |finding| {
                std.debug.print("welcome @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            }
            try testing.expectEqual(@as(usize, 0), findings.items.len);
        }

        // The folder the person picks is the Location field.
        typeInto(&scene.sheet.location_buffer, sandbox.path());
        // The examples are a page of their own: Examples, beside New project
        // and Open folder…, opens it.
        {
            try harness.open();
            const button = dvui.tagGet(welcome.tags.examples) orelse return error.NoExamplesButton;
            try testing.expect(button.visible);
            // A frame that draws nothing would drop every widget's state.
            scene.draw();
            try harness.close();
            const middle = button.rect.center();
            try harness.clickAt(&scene, middle.x, middle.y);
        }
        try harness.settle(&scene, 12);
        try testing.expectEqual(welcome.Page.examples, scene.sheet.page);
        const index = try exampleIndex("sky_climb");
        try harness.open();
        const found = dvui.tagGet(welcome.example_tags[index]) orelse return error.NoExampleButton;
        try testing.expect(found.visible);
        try testing.expect(found.rect.y + found.rect.h <= @as(f32, @floatFromInt(height)));
        try harness.moveToTag(welcome.example_tags[index]);
        try harness.press();
        scene.draw();
        try harness.close();
        try harness.open();
        try harness.release();
        scene.draw();
        try harness.close();
        try harness.settle(&scene, 2);

        const opened = scene.sheet.takeOpened() orelse {
            if (scene.sheet.status) |status| std.debug.print("@{d}: {s}\n", .{ scale, status.text });
            return error.NothingOpened;
        };
        try testing.expect(std.mem.endsWith(u8, opened, "Sky-Climb"));
        try testing.expect(welcome.isProject(testing.allocator, std.testing.io, opened));
    }
}

/// The physical rect of the visible widget whose text is exactly `text`, from
/// a dump of one frame of `scene` (null when nothing visible shows it).
fn visibleText(harness: anytype, scene: anytype, text: []const u8) !?@import("ui_lint.zig").Rect {
    const ui_dump = @import("ui_dump.zig");
    var dump = try ui_dump.captureUi(testing.allocator, harness, scene, .{ .pane = .welcome, .scale = harness.scale });
    defer dump.deinit();
    var found: ?@import("ui_lint.zig").Rect = null;
    for (dump.frame.widgets) |widget| {
        if (widget.visible and std.mem.eql(u8, widget.text, text)) found = widget.physical;
    }
    return found;
}

test "Create with no name says so where the person is looking, and hands the keyboard to Name, at 1.0 and 1.75" {
    // The clean-account live gate (2026-09-27, `05-top.png`): the sheet was
    // scrolled to Create, Create was pressed with no name, and "Give your game
    // a name first." went into the banner at the TOP of the sheet — off screen.
    // Nothing seemed to happen.
    const ui_dump = @import("ui_dump.zig");
    const harness_mod = @import("pane_test_harness.zig");
    const message = "Give your game a name first.";
    for (ui_dump.scales) |scale| {
        // Short enough that the old sheet scrolled and Create was below the
        // fold; Create is on the page's heading now, with the gallery
        // scrolling inside its own box under it, so it is on screen at once.
        const width: u32 = @intFromFloat(@round(1000 * scale));
        const height: u32 = @intFromFloat(@round(560 * scale));
        var harness = try harness_mod.openShared(testing.allocator, width, height);
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var scene = ui_dump.WelcomeScene.init(testing.allocator);
        defer scene.deinit();
        try harness.settle(&scene, ui_dump.Run.settle_frames);

        // Scroll down to Create the way a person does.
        try harness.open();
        try harness.moveTo(@as(f32, @floatFromInt(width)) / 2, @as(f32, @floatFromInt(height)) / 2);
        scene.draw();
        try harness.close();
        const bottom: f32 = @floatFromInt(height);
        var create: ?@import("ui_lint.zig").Rect = null;
        var notches: usize = 0;
        // Room for the gallery to grow: each template is a card above Create,
        // and a notch here moves the sheet two pixels (60 was enough for four
        // templates and not for five).
        while (notches < 400) : (notches += 1) {
            if (try visibleText(&harness, &scene, "Create")) |rect| {
                if (rect.y >= 0 and rect.y + rect.h <= bottom) {
                    create = rect;
                    break;
                }
            }
            try harness.open();
            try harness.wheel(-2);
            scene.draw();
            try harness.close();
            try harness.settle(&scene, 2);
        }
        const button = create orelse return error.NoCreateButton;
        // Nothing had to scroll to reach it.
        try testing.expectEqual(@as(usize, 0), notches);

        try harness.clickAt(&scene, button.x + button.w / 2, button.y + button.h / 2);
        try harness.settle(&scene, 12);
        try testing.expect(scene.sheet.status != null);
        try testing.expectEqualStrings(message, scene.sheet.status.?.text);

        // The words are on screen — wherever they are drawn.
        const shown = (try visibleText(&harness, &scene, message)) orelse {
            std.debug.print("@{d}: \"{s}\" is not on screen after Create\n", .{ scale, message });
            return error.MessageOffScreen;
        };
        try testing.expect(shown.y >= 0);
        try testing.expect(shown.y + shown.h <= @as(f32, @floatFromInt(height)));
        {
            // For a person to look at (`.zig-cache/ui-review/`).
            const headless = @import("../gpu/headless.zig");
            const pixels = try headless.readback(testing.allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
            defer testing.allocator.free(pixels);
            try ui_dump.writeShot(testing.allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, if (scale == 1) ".zig-cache/ui-review/welcome-name-error-100.png" else ".zig-cache/ui-review/welcome-name-error-175.png");
        }

        // The keyboard is in Name: typing names the game.
        try harness.open();
        try harness.typeText("Pong");
        scene.draw();
        try harness.close();
        try harness.settle(&scene, 2);
        try testing.expectEqualStrings("Pong", scene.sheet.nameText());

        // And the sheet still lints clean with the message where it is.
        var dump = try ui_dump.captureUi(testing.allocator, &harness, &scene, .{ .pane = .welcome, .scale = scale });
        defer dump.deinit();
        var findings = try dump.lint(testing.allocator, .{});
        defer findings.deinit();
        for (findings.items) |finding| {
            std.debug.print("welcome (name error) @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        try testing.expectEqual(@as(usize, 0), findings.items.len);
    }
}

/// Where `name` is in `templates.examples`.
fn exampleIndex(name: []const u8) !usize {
    for (templates.examples, 0..) |example, index| {
        if (std.mem.eql(u8, example.name, name)) return index;
    }
    return error.NoSuchExample;
}

test "plannedPath joins the location and the folder name, and needs both" {
    var pane = sheet();
    defer pane.deinit();
    try testing.expectEqual(@as(?[]u8, null), pane.plannedPath(testing.allocator));

    typeInto(&pane.name_buffer, "Space Fox!");
    typeInto(&pane.location_buffer, "/games");
    const planned = pane.plannedPath(testing.allocator).?;
    defer testing.allocator.free(planned);
    try testing.expect(std.mem.endsWith(u8, planned, "Space-Fox"));
    try testing.expect(std.mem.startsWith(u8, planned, "/games"));

    typeInto(&pane.name_buffer, "***");
    try testing.expectEqual(@as(?[]u8, null), pane.plannedPath(testing.allocator));
}

test "selectTemplate ignores an index the template list does not have" {
    var pane = sheet();
    defer pane.deinit();
    pane.selectTemplate(templates.all.len + 3);
    try testing.expect(pane.template < templates.all.len);
    pane.selectTemplate(0);
    try testing.expectEqualStrings(templates.all[0].name, pane.templateName());
}

test "folderName keeps a name usable as a directory" {
    var buffer: [96]u8 = undefined;
    try testing.expectEqualStrings("My-Game", welcome.folderName(&buffer, "My Game"));
    try testing.expectEqualStrings("fox", welcome.folderName(&buffer, "  fox  "));
    try testing.expectEqualStrings("a-b", welcome.folderName(&buffer, "a / b"));
    try testing.expectEqualStrings("Fox2.0", welcome.folderName(&buffer, "Fox2.0"));
    try testing.expectEqualStrings("", welcome.folderName(&buffer, "***"));
    try testing.expectEqualStrings("", welcome.folderName(&buffer, ".."));
}

test "prettyTemplateName turns a template id into a heading" {
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("Empty", welcome.prettyTemplateName(&buffer, "empty"));
    try testing.expectEqualStrings("Sandbox 3D", welcome.prettyTemplateName(&buffer, "sandbox3d"));
    try testing.expectEqualStrings("Top Down 2D", welcome.prettyTemplateName(&buffer, "top_down_2d"));
    try testing.expectEqualStrings("Platformer", welcome.prettyTemplateName(&buffer, "platformer"));
    // Every shipped template gets a non-empty heading, and no two cards get the
    // same one (the heading is all the picker gives you to tell them apart).
    var headings: [templates.all.len][64]u8 = undefined;
    var lengths: [templates.all.len]usize = undefined;
    for (templates.all, 0..) |template, index| {
        const heading = welcome.prettyTemplateName(&headings[index], template.name);
        try testing.expect(heading.len > 0);
        lengths[index] = heading.len;
        for (0..index) |other| {
            try testing.expect(!std.mem.eql(u8, heading, headings[other][0..lengths[other]]));
        }
    }
}

test "every template card has a description, and its controls line fits the card" {
    // What `drawTemplateCard` puts under the heading. The controls buffer there
    // is 192 bytes; a longer line would silently fall back to the bare controls
    // text, so keep the gallery's copy inside it.
    for (templates.all) |template| {
        try testing.expect(template.description.len > 0);
        // One line each: the card wraps, it does not honour newlines.
        try testing.expect(std.mem.indexOfScalar(u8, template.description, '\n') == null);
        try testing.expect(std.mem.indexOfScalar(u8, template.controls, '\n') == null);
        try testing.expect("Controls: ".len + template.controls.len < 192);
    }
    // The two gameplay templates say which keys they read; `empty` has none.
    try testing.expectEqualStrings("", templates.find("empty").?.controls);
    try testing.expect(std.mem.indexOf(u8, templates.find("platformer").?.controls, "Space") != null);
    try testing.expect(std.mem.indexOf(u8, templates.find("top_down_2d").?.controls, "WASD") != null);
}

test "templateCardWidth: the row of cards fills the width it was given, and no more" {
    // `drawTemplateCard`'s box hands its own padding and border back to dvui as
    // extra size beyond what `templateCardWidth` returns (Options.zig:
    // "padding/border/margin will be added to this"), so this reproduces that
    // chrome the same way `drawNewProject` does, and checks the contract
    // `templateCardWidth` exists to hold. A regression here means a card
    // silently overflows off the sheet, which a headless test could not
    // otherwise catch (found 2026-09-03 by reading a real capture: the fourth
    // of four cards was clipped to a sliver).
    //
    // The bound is deliberately TWO-SIDED. "Never exceeds the row" alone is
    // satisfied by any small number — a function that returned 1 px would pass
    // it while making the gallery useless — so the row must also come within a
    // pixel of filling its width. That is the half with teeth.
    const theme = ds.tokens.current;
    const chrome = 2 * (theme.space_md + theme.border_width);
    const count = templates.all.len;
    // The two-column layout's minimum trigger width and a roomy maximized one
    // (welcome.zig: two_column_min_width / page_max_width halved).
    for ([_]f32{ 300, 442, 900 }) |row_width| {
        const card_width = welcome.templateCardWidth(row_width, count);
        try testing.expect(card_width > 0);
        const n: f32 = @floatFromInt(count);
        const total = n * (card_width + chrome) + (n - 1) * theme.space_sm;
        try testing.expect(total <= row_width + 0.01);
        try testing.expect(total >= row_width - 1.0);
        // Every card gets the same width, and it is the whole leftover split
        // evenly: one more pixel each would not fit.
        const too_wide = n * (card_width + 1 + chrome) + (n - 1) * theme.space_sm;
        try testing.expect(too_wide > row_width);
    }
}

// **A template card is never narrower than its prose.**
//
// Found by the live drive at 175 % on a person's 1280 px window (2026-09-06):
// the form column is ~420 logical px there, four cards split it into 85 px
// each, and every description broke INSIDE words — "a spinning cu / be",
// "PlayerControll / er with coyot / e time", and the title itself as "Top Down
// 2 / D". No lint rule can see that: the text is not clipped, it wraps, and it
// wraps badly. So the gallery lays out in as many ROWS as it needs, and this is
// the floor that decides how many cards fit one.
test "the template gallery gives every card room for a word" {
    const theme = ds.tokens.current;
    const chrome = 2 * (theme.space_md + theme.border_width);
    const count = templates.all.len;
    // 420 is the two-column form share on the person's window; 300 is the
    // narrowest the two-column layout is ever asked for; 900 is maximized.
    for ([_]f32{ 300, 420, 530, 900 }) |row_width| {
        const per_row = welcome.templatesPerRow(row_width, count);
        try testing.expect(per_row >= 1);
        try testing.expect(per_row <= count);
        const card_width = welcome.templateCardWidth(row_width, per_row);
        // Wide enough to read…
        try testing.expect(card_width >= welcome.min_card_content_width - 0.01 or per_row == 1);
        // …and the row still fits.
        const n: f32 = @floatFromInt(per_row);
        const total = n * (card_width + chrome) + (n - 1) * theme.space_sm;
        try testing.expect(total <= row_width + 0.01);
    }
    // The proof it can say no: a row wide enough for all of them puts them all
    // on one line, and a narrow one does not.
    try testing.expectEqual(count, welcome.templatesPerRow(2000, count));
    try testing.expect(welcome.templatesPerRow(420, count) < count);
}

test "typing a name leaves the template cards where they were: the Creates line's room is kept, at 1.0 and 1.75" {
    // The first-hour walk (2026-12-05, F3): the first letter of a name added
    // "Creates <path>" under Location and pushed every template card about
    // 40 px down, under the pointer on its way to one. The sheet's home is
    // `ui_dump.WelcomeScene.fixed_home`, longer than the line has room for, so
    // the result is the same on every machine: a test runner's own home folder
    // is long enough to wrap a line that spells it out. A location outside the
    // home is just as long, and the line keeps its end, the folder it names,
    // by losing its middle. Both are checked to be longer than the line's
    // room, or the test would pass without ever cutting anything.
    const ui_dump = @import("ui_dump.zig");
    const harness_mod = @import("pane_test_harness.zig");
    const dvui = @import("dvui");
    const outside_home = "/srv/projects-kept-on-a-shared-drive/a-team-folder-inside-it/one-more-for-this-year/and-one-for-this-month/and-one-for-this-week/and-one-more-for-today/and-the-last-one/games";
    const spelled_home = "Creates " ++ ui_dump.WelcomeScene.fixed_home ++ "/zigame/Pong";
    for (ui_dump.scales) |scale| {
        for ([_][]const u8{ ui_dump.WelcomeScene.fixed_location, outside_home }) |location| {
            const width: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_width)) * scale));
            const height: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_height)) * scale));
            var harness = try harness_mod.openShared(testing.allocator, width, height);
            defer harness.deinit();
            harness.scale = scale;
            harness.fixed_clock = true;
            var scene = ui_dump.WelcomeScene.init(testing.allocator);
            defer scene.deinit();
            typeInto(&scene.sheet.location_buffer, location);
            try harness.settle(&scene, ui_dump.Run.settle_frames);
            try harness.open();
            const before = (dvui.tagGet(welcome.template_tags[0]) orelse return error.NoTemplateCard).rect;
            scene.draw();
            try harness.close();

            typeInto(&scene.sheet.name_buffer, "Pong");
            try harness.settle(&scene, 6);
            try harness.open();
            const after = (dvui.tagGet(welcome.template_tags[0]) orelse return error.NoTemplateCard).rect;
            scene.draw();
            try harness.close();
            // Nothing under the line moved…
            if (before.y != after.y) {
                std.debug.print("@{d}, location {s}: the first template card moved from y {d:.2} to {d:.2} when a name was typed\n", .{ scale, location, before.y, after.y });
                return error.CardsMoved;
            }
            // …because the line is there, on one line, its words no wider
            // than its room, ending in the folder it names.
            var dump = try ui_dump.captureUi(testing.allocator, &harness, &scene, .{ .pane = .welcome, .scale = scale });
            defer dump.deinit();
            var lines: usize = 0;
            for (dump.frame.widgets) |widget| {
                if (!widget.visible or !std.mem.startsWith(u8, widget.text, "Creates ")) continue;
                lines += 1;
                const under_home = std.mem.eql(u8, location, ui_dump.WelcomeScene.fixed_location);
                const spelled_out = if (under_home) spelled_home else try std.fmt.allocPrint(testing.allocator, "Creates {s}/Pong", .{location});
                defer if (!under_home) testing.allocator.free(spelled_out);
                try harness.open();
                const font = ds.font(ds.tokens.current.font_size_md);
                const natural = font.textSize(widget.text);
                const whole = font.textSize(spelled_out);
                scene.draw();
                try harness.close();
                if (!std.mem.endsWith(u8, widget.text, "Pong") or widget.content.w < natural.w - 0.001 or widget.content.h > natural.h + 0.5) {
                    std.debug.print("@{d}: the Creates line \"{s}\" needs {d:.2} x {d:.2} and is given {d:.2} x {d:.2}\n", .{ scale, widget.text, natural.w, natural.h, widget.content.w, widget.content.h });
                    return error.CreatesLineCut;
                }
                // The path spelled out whole is wider than the line's room…
                if (whole.w <= widget.content.w) {
                    std.debug.print("@{d}: \"{s}\" ({d:.2} wide) fits the line's {d:.2}, so nothing here is cut\n", .{ scale, spelled_out, whole.w, widget.content.w });
                    return error.PathTooShort;
                }
                // …so under the home it is written from `~`, and outside it the
                // path loses its middle.
                if (under_home) {
                    try testing.expect(std.mem.indexOf(u8, widget.text, ui_dump.WelcomeScene.fixed_home) == null);
                } else {
                    try testing.expect(std.mem.indexOf(u8, widget.text, "…") != null);
                }
            }
            try testing.expectEqual(@as(usize, 1), lines);
        }
    }
}
