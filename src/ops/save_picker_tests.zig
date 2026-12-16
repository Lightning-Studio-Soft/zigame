//! **The save-slot picker, through the ops doors** (docs/UI.md → "Saved games: the slot picker").
//!
//! The top-down template's title carries a `Continue` (a `SaveSlots` in
//! `latest` mode) and a `Saves` list (`list` mode); its pause menu has a Save
//! button. Everything below is driven the way a player and the agent drive the
//! game — `save_game`, `inject_input` + `step`, `screen_layout`, `get_screens`
//! — so what passes here is what `zigame run` does.
//!
//! "When" is the save file's modified time, so the tests PIN it
//! (`setTimestamps`) rather than sleeping between two saves: newest-first is
//! then the same answer on every machine and every filesystem.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The three window sizes every screen must lay out clean at (the Phase 11
/// gate's three).
const window_sizes = [_][2]u32{ .{ 1280, 720 }, .{ 1920, 1080 }, .{ 800, 600 } };

/// A fixed "now" for the saves' modified times: 2025-09-24 07:46:40 UTC.
const base_time: i64 = 1_758_700_000;

const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    /// A fresh top-down project, its scene loaded and its start screens up —
    /// what `zigame run` does the moment the game starts.
    fn init() !Game {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "top_down_2d", "Picker", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.showStartScreens();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Game) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Game) api.Ops {
        return self.session.ops();
    }

    /// Save, then pin the file's modified time `age` seconds after
    /// `base_time`, so which save is newest is decided by the test.
    fn saveAt(self: *Game, slot: []const u8, age: i64) !void {
        try self.ops().saveGame(.{ .slot = slot });
        var name_buffer: [96]u8 = undefined;
        const relative = try std.fmt.bufPrint(&name_buffer, "saves/{s}.json", .{slot});
        const absolute = try std.fs.path.join(allocator, &.{ self.root, relative });
        defer allocator.free(absolute);
        const stamp = std.Io.Timestamp.fromNanoseconds(@as(i96, base_time + age) * std.time.ns_per_s);
        // Through an open FILE: Zig master's `Dir.setTimestamps` is still a
        // `TODO` panic on Windows, the handle-based call is implemented.
        const file = try std.Io.Dir.cwd().openFile(std.testing.io, absolute, .{ .mode = .read_write });
        defer file.close(std.testing.io);
        try file.setTimestamps(std.testing.io, .{ .modify_timestamp = .{ .new = stamp } });
    }

    fn tap(self: *Game, action: []const u8) !void {
        try self.ops().injectInput(.{ .kind = .action, .name = action, .phase = .press, .frames = 1 });
        try self.ops().step(2);
    }

    fn tapButton(self: *Game, button: []const u8) !void {
        try self.ops().injectInput(.{ .kind = .gamepad_button, .name = button, .phase = .press, .frames = 1 });
        try self.ops().step(2);
    }

    fn isShown(self: *Game, name: []const u8) !bool {
        const list = try self.ops().getScreens(allocator);
        defer Session.freeScreens(allocator, list);
        for (list) |row| {
            if (std.mem.eql(u8, row.name, name)) return row.shown;
        }
        return error.NoSuchScreen;
    }

    fn focusName(self: *Game, screen: []const u8, buffer: []u8) ![]const u8 {
        const list = try self.ops().getScreens(allocator);
        defer Session.freeScreens(allocator, list);
        for (list) |row| {
            if (!std.mem.eql(u8, row.name, screen)) continue;
            const length = @min(row.focus.len, buffer.len);
            @memcpy(buffer[0..length], row.focus[0..length]);
            return buffer[0..length];
        }
        return error.NoSuchScreen;
    }

    fn layout(self: *Game, screen: []const u8, width: u32, height: u32) !api.ScreenLayout {
        return self.ops().screenLayout(allocator, .{ .screen = screen, .width = width, .height = height });
    }

    fn find(self: *Game, name: []const u8) !Entity {
        var iter = self.session.world.entityIterator();
        while (iter.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        return error.NoSuchEntity;
    }

    /// Everything that can move is part of the save, so "load restores the
    /// state" can be asserted on the whole state digest, not on a hand-picked
    /// field or two.
    fn persistEverythingThatMoves(self: *Game) !void {
        var iter = self.session.world.entityIterator();
        while (iter.next()) |entity| {
            if (self.session.world.getComponent(entity, components.Transform) == null) continue;
            if (self.session.world.getComponent(entity, components.Persist) != null) continue;
            try self.ops().setComponent(.{ .entity = entity, .component = "Persist", .fields_json = "{}" });
        }
    }
};

/// The widgets of one laid-out screen whose kind is `kind`, in draw order, as
/// "name:text" lines — what a person would read off the screen.
fn widgetLines(laid: api.ScreenLayout, kind: []const u8, out: *std.ArrayList([]u8)) !void {
    for (laid.widgets) |widget| {
        if (!std.mem.eql(u8, widget.kind, kind)) continue;
        try out.append(allocator, try std.fmt.allocPrint(allocator, "{s}:{s}", .{ widget.name, widget.text }));
    }
}

fn freeLines(list: *std.ArrayList([]u8)) void {
    for (list.items) |line| allocator.free(line);
    list.deinit(allocator);
}

fn widgetNamed(laid: api.ScreenLayout, name: []const u8) ?api.ScreenWidget {
    for (laid.widgets) |widget| {
        if (std.mem.eql(u8, widget.name, name)) return widget;
    }
    return null;
}

// ─── The picker is there, and invisible until there is something to pick ──

test "save picker: the title carries Continue and the saves list, and neither takes room before a save exists" {
    var game = try Game.init();
    defer game.deinit();

    // The screen FILE holds the two widgets — what a person added from the
    // palette, and what the agent reads.
    try game.ops().loadScene("ui/title.json");
    var continues: usize = 0;
    var lists: usize = 0;
    for (game.session.world.entitiesWith(components.SaveSlots)) |entity| {
        const widget = game.session.world.getComponent(entity, components.SaveSlots).?;
        switch (widget.mode) {
            .latest => continues += 1,
            .list => lists += 1,
        }
    }
    try expectEqual(@as(usize, 1), continues);
    try expectEqual(@as(usize, 1), lists);
    try game.ops().loadScene("scenes/main.json");
    game.session.showStartScreens();

    // With no save, the shown title is exactly Play and Quit: nothing
    // collapsed leaves a hole, nothing unfocusable is first.
    try game.ops().setPlayState(.playing);
    try game.ops().step(1);
    const laid = try game.layout("title", 1280, 720);
    defer Session.freeScreenLayout(allocator, laid);
    var buttons: std.ArrayList([]u8) = .empty;
    defer freeLines(&buttons);
    try widgetLines(laid, "Button", &buttons);
    try expectEqual(@as(usize, 2), buttons.items.len);
    try expectEqualStrings("PlayButton:Play", buttons.items[0]);
    try expectEqualStrings("QuitButton:Quit", buttons.items[1]);
    var slots: std.ArrayList([]u8) = .empty;
    defer freeLines(&slots);
    try widgetLines(laid, "SaveSlots", &slots);
    try expectEqual(@as(usize, 0), slots.items.len);
}

// ─── Two saves, newest first ──────────────────────────────────────────────

test "save picker: two saves are listed newest first, Continue names the newest, and the title lays out clean" {
    var game = try Game.init();
    defer game.deinit();
    try game.saveAt("alpha", 0);
    try game.saveAt("bravo", 60);

    // `list_saves` is newest first — the order the picker shows.
    const saves = try game.ops().listSaves(allocator);
    defer Session.freeSaveList(allocator, saves);
    try expectEqual(@as(usize, 2), saves.len);
    try expectEqualStrings("bravo", saves[0].slot);
    try expectEqualStrings("alpha", saves[1].slot);

    // The title was up before the saves were written: it follows them without
    // being shown again.
    try game.ops().setPlayState(.playing);
    try game.ops().step(1);
    const laid = try game.layout("title", 1280, 720);
    defer Session.freeScreenLayout(allocator, laid);
    var buttons: std.ArrayList([]u8) = .empty;
    defer freeLines(&buttons);
    try widgetLines(laid, "Button", &buttons);
    const expected = [_][]const u8{
        "bravo.continue:Continue",
        "PlayButton:Play",
        "bravo:bravo · 0:00",
        "bravo.delete:Delete",
        "alpha:alpha · 0:00",
        "alpha.delete:Delete",
        "QuitButton:Quit",
    };
    for (buttons.items) |line| std.debug.print("{s}\n", .{line});
    try expectEqual(expected.len, buttons.items.len);
    for (expected, buttons.items) |want, got| try expectEqualStrings(want, got);
    // The newest is on top, and the whole column is in the window.
    try expect(widgetNamed(laid, "bravo").?.y < widgetNamed(laid, "alpha").?.y);

    var findings: usize = 0;
    for (window_sizes) |size| {
        const measured = try game.layout("title", size[0], size[1]);
        defer Session.freeScreenLayout(allocator, measured);
        for (measured.findings) |finding| {
            std.debug.print("title {d}x{d}: {s} {s}: {s}\n", .{ size[0], size[1], finding.rule, finding.widget, finding.detail });
            findings += 1;
        }
    }
    try expectEqual(@as(usize, 0), findings);
}

test "save picker: a screen that is not up is measured with its saves too" {
    var game = try Game.init();
    defer game.deinit();
    try game.saveAt("alpha", 0);
    // Take the title down; `screen_layout` then opens it cold — which is what
    // `zigame screen . layout title` does — and still lists the save.
    _ = game.session.hideScreenNamed("title");
    try expect(!try game.isShown("title"));
    const laid = try game.layout("title", 800, 600);
    defer Session.freeScreenLayout(allocator, laid);
    try expect(widgetNamed(laid, "alpha.continue") != null);
    try expect(widgetNamed(laid, "alpha.delete") != null);
    try expectEqual(@as(usize, 0), laid.findings.len);
}

// ─── Continue loads the newest, and the state comes back ──────────────────

test "save picker: Continue loads the newest save and the state digest comes back to it" {
    var game = try Game.init();
    defer game.deinit();
    // The title is drawn OVER the pause menu in this test, so the pause menu
    // keeps the world frozen after Continue has taken the title down: the
    // digest is then compared with nothing having moved since the load. A
    // screen is a scene file, so that is one field through the usual ops.
    try game.ops().loadScene("ui/title.json");
    const root = try game.find("Screen");
    try game.ops().setComponent(.{ .entity = root, .component = "Screen", .fields_json = "{\"order\":300}" });
    try game.ops().saveScene("ui/title.json");
    try game.ops().loadScene("scenes/main.json");
    game.session.showStartScreens();
    try game.persistEverythingThatMoves();
    try game.ops().setPlayState(.playing);
    try game.tap("ui_accept"); // Play: title down, HUD up, the world runs

    try game.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    try game.ops().step(30);
    try game.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .release });
    // Freeze the world under the pause menu, then save: nothing moves between
    // the save and the digest taken of it.
    try game.tap("pause");
    try expect(try game.isShown("pause"));
    try game.saveAt("older", 0);
    try game.saveAt("newer", 60);
    const saved = game.session.stateDigest();
    const saved_x = game.session.world.getComponent(try game.find("Player"), components.Transform).?.position[0];

    // Play on: the state moves away from the save.
    try game.tap("pause");
    try game.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    try game.ops().step(40);
    try game.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .release });
    try game.tap("pause");
    try expect(game.session.stateDigest() != saved);
    try expect(game.session.world.getComponent(try game.find("Player"), components.Transform).?.position[0] > saved_x + 0.1);

    // The title again (over the paused game), and Continue is the first thing
    // focused: one press loads the newest save.
    try game.ops().showScreen(.{ .name = "title" });
    try game.ops().step(1);
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("newer.continue", try game.focusName("title", &buffer));
    try game.tap("ui_accept");

    // Continue's own rows took the title down and put the HUD up…
    try expect(!try game.isShown("title"));
    try expect(try game.isShown("hud"));
    // …and the world is the saved one, digest for digest (the pause menu is
    // still up, so nothing has moved since the load).
    try expect(try game.isShown("pause"));
    try expectEqual(saved, game.session.stateDigest());
}

// ─── Keys, a gamepad and the mouse all reach a row ────────────────────────

test "save picker: keys walk to a slot and load it, and the gamepad deletes one only when asked twice" {
    var game = try Game.init();
    defer game.deinit();
    try game.saveAt("alpha", 0);
    try game.saveAt("bravo", 60);
    try game.ops().setPlayState(.playing);
    try game.ops().step(1);

    var buffer: [64]u8 = undefined;
    try expectEqualStrings("bravo.continue", try game.focusName("title", &buffer));
    // Down past Play onto the first row of the list, then right onto its
    // Delete — the focus walk by position, no tab order authored.
    try game.tap("ui_down");
    try expectEqualStrings("PlayButton", try game.focusName("title", &buffer));
    try game.tap("ui_down");
    try expectEqualStrings("bravo", try game.focusName("title", &buffer));
    try game.tap("ui_down");
    try expectEqualStrings("alpha", try game.focusName("title", &buffer));
    try game.tapButton("dpright");
    try expectEqualStrings("alpha.delete", try game.focusName("title", &buffer));

    // South once: the question, and nothing deleted.
    try game.tapButton("south");
    {
        const laid = try game.layout("title", 1280, 720);
        defer Session.freeScreenLayout(allocator, laid);
        try expectEqualStrings("Delete alpha?", widgetNamed(laid, "alpha").?.text);
        try expectEqualStrings("Confirm", widgetNamed(laid, "alpha.delete").?.text);
    }
    var saves = try game.ops().listSaves(allocator);
    try expectEqual(@as(usize, 2), saves.len);
    Session.freeSaveList(allocator, saves);

    // East (`ui_back`) takes the question back.
    try game.tapButton("east");
    {
        const laid = try game.layout("title", 1280, 720);
        defer Session.freeScreenLayout(allocator, laid);
        try expectEqualStrings("Delete", widgetNamed(laid, "alpha.delete").?.text);
    }

    // Asked again, and answered after a moment: alpha is gone, the list
    // follows, and the focus lands on what is now the last row's delete.
    try game.tapButton("south");
    try game.ops().step(15);
    try game.tapButton("south");
    saves = try game.ops().listSaves(allocator);
    defer Session.freeSaveList(allocator, saves);
    try expectEqual(@as(usize, 1), saves.len);
    try expectEqualStrings("bravo", saves[0].slot);
    try game.ops().step(1);
    try expectEqualStrings("bravo.delete", try game.focusName("title", &buffer));
    {
        const laid = try game.layout("title", 1280, 720);
        defer Session.freeScreenLayout(allocator, laid);
        try expect(widgetNamed(laid, "alpha") == null);
    }

    // Left onto the row, accept: bravo loads and the game starts.
    try game.tap("ui_left");
    try expectEqualStrings("bravo", try game.focusName("title", &buffer));
    try game.tap("ui_accept");
    try expect(!try game.isShown("title"));
    try expect(try game.isShown("hud"));
}

test "save picker: a mouse click on a row loads that save" {
    var game = try Game.init();
    defer game.deinit();
    const player = try game.find("Player");
    try game.ops().setComponent(.{ .entity = player, .component = "Persist", .fields_json = "{\"key\":\"player\"}" });
    game.session.world.getComponentMut(player, components.Transform).?.position[0] = 3;
    try game.saveAt("there", 0);
    game.session.world.getComponentMut(player, components.Transform).?.position[0] = -2;
    try game.saveAt("here", 60);

    try game.ops().setPlayState(.playing);
    try game.ops().step(1);
    const laid = try game.layout("title", 1280, 720);
    defer Session.freeScreenLayout(allocator, laid);
    const row = widgetNamed(laid, "there") orelse return error.NoRow;
    const x = row.x + row.w / 2;
    const y = row.y + row.h / 2;
    try game.ops().injectInput(.{ .kind = .mouse_move, .x = x, .y = y });
    try game.ops().step(2);
    try game.ops().injectInput(.{ .kind = .mouse_button, .name = "left", .x = x, .y = y, .phase = .press, .frames = 1 });
    try game.ops().step(2);
    try expect(!try game.isShown("title"));
    // The OLDER save, because that is the row that was clicked.
    const restored = game.session.world.getComponent(player, components.Transform).?.position[0];
    try expect(@abs(restored - 3) < 0.2);
}

// ─── The pause menu makes the save the title then offers ──────────────────

test "save picker: the pause menu's Save writes a slot the title then offers" {
    var game = try Game.init();
    defer game.deinit();
    try game.ops().setPlayState(.playing);
    try game.tap("ui_accept"); // Play
    try game.tap("pause");
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("ResumeButton", try game.focusName("pause", &buffer));
    try game.tap("ui_down");
    try expectEqualStrings("SaveButton", try game.focusName("pause", &buffer));
    try game.tap("ui_accept");

    const saves = try game.ops().listSaves(allocator);
    defer Session.freeSaveList(allocator, saves);
    try expectEqual(@as(usize, 1), saves.len);
    try expectEqualStrings("quick", saves[0].slot);
    // The button says it happened.
    const laid = try game.layout("pause", 1280, 720);
    defer Session.freeScreenLayout(allocator, laid);
    try expectEqualStrings("Saved", widgetNamed(laid, "SaveButton").?.text);

    // Resume, then back at the title: Continue now offers it.
    try game.tap("pause");
    try expect(!try game.isShown("pause"));
    try game.ops().showScreen(.{ .name = "title" });
    try game.ops().step(1);
    try expectEqualStrings("quick.continue", try game.focusName("title", &buffer));
}

// ─── The template's own save is its progress ──────────────────────────────

fn countPickups(game: *Game) usize {
    var count: usize = 0;
    var iter = game.session.world.entityIterator();
    while (iter.next()) |entity| {
        const tag = game.session.world.getComponent(entity, components.Tag) orelse continue;
        if (std.mem.eql(u8, tag.slice(), "pickup")) count += 1;
    }
    return count;
}

test "save picker: the top-down template's Save and Continue bring back the pickups and the count" {
    var game = try Game.init();
    defer game.deinit();
    try game.ops().setPlayState(.playing);
    try game.tap("ui_accept"); // Play
    // Walk onto the pickup below the start: the template's own play test path.
    try game.ops().injectInput(.{ .kind = .action, .name = "down", .phase = .press, .frames = 60 });
    try game.ops().step(80);
    const coins = components.variables_mod.getNumber(&game.session.world, "coins") orelse return error.NoCoins;
    try expectEqual(@as(f64, 1), coins);
    const left = countPickups(&game);
    try expectEqual(@as(usize, 2), left);

    // Save the way a player does: pause, Save, resume.
    try game.tap("pause");
    try game.tap("ui_down");
    try game.tap("ui_accept");
    try game.tap("pause");
    try expect(!try game.isShown("pause"));

    // The game moves on: another pickup gone, the count up.
    var iter = game.session.world.entityIterator();
    while (iter.next()) |entity| {
        const tag = game.session.world.getComponent(entity, components.Tag) orelse continue;
        if (!std.mem.eql(u8, tag.slice(), "pickup")) continue;
        game.session.world.destroyEntity(entity);
        break;
    }
    try game.ops().setVariable(.{ .name = "coins", .number = 2 });
    try expectEqual(@as(usize, 1), countPickups(&game));

    // The title, Continue: the pickups and the count are what was saved.
    try game.ops().showScreen(.{ .name = "title" });
    try game.ops().step(1);
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("quick.continue", try game.focusName("title", &buffer));
    try game.tap("ui_accept");
    try expect(!try game.isShown("title"));
    try expectEqual(@as(f64, 1), components.variables_mod.getNumber(&game.session.world, "coins").?);
    try expectEqual(left, countPickups(&game));
}
