//! **The card for a project on an older zigame** through the pane harness
//! (docs/EDITOR.md → "A project on an older zigame"): a version that is here
//! takes the project with no card; one that is not is asked about; nothing is
//! requested before the click; the click downloads, shows how far it is and
//! ends with the project's version chosen; "this time" opens it here once; Esc
//! and Cancel stop. Every button is a keyboard stop and the card lints clean
//! at 1.0 and 1.75. The releases, their key and the network are the test's own.
const std = @import("std");
const dvui = @import("dvui");
const engine_card = @import("engine_card.zig");
const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");
const engine_store = @import("../package/engine_store.zig");
const store_testing = @import("../package/engine_store_testing.zig");
const Patience = @import("../harness/patience.zig").Patience;

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const Versions = engine_card.Versions;

/// A 1.2.0 release with an empty store, a project on 1.0.0, and the sheet.
const Bench = struct {
    releases: store_testing.Fixture,
    versions: Versions,
    root: []const u8,
    scene: ui_dump.WelcomeScene,
    harness: harness_mod.Harness,

    fn init(self: *Bench, scale: f32) !void {
        try self.releases.init();
        errdefer self.releases.deinit();
        self.versions = .init(allocator, self.releases.store());
        errdefer self.versions.deinit();
        self.versions.released = true;
        self.versions.ours = "1.2.0";
        self.versions.fetcher = self.releases.net.fetcher();
        self.versions.now_seconds = store_testing.now;
        const arena = self.releases.arena.allocator();
        self.root = try std.fs.path.join(arena, &.{ self.releases.sandbox.path(), "game" });
        try store_testing.writeFile(try std.fs.path.join(arena, &.{ self.root, "project.json" }), "{\"name\":\"Game\",\"engine\":\"1.0.0\"}");
        self.harness = try harness_mod.openShared(allocator, @intFromFloat(@round(900 * scale)), @intFromFloat(@round(560 * scale)));
        errdefer self.harness.deinit();
        self.harness.scale = scale;
        self.harness.fixed_clock = true;
        self.scene = .init(allocator);
        // The header names the zigame the card says this is.
        self.scene.sheet.shown_version = self.versions.ours;
    }

    fn deinit(self: *Bench) void {
        self.scene.deinit();
        self.harness.deinit();
        self.versions.deinit();
        self.releases.deinit();
    }

    /// What the frame loop does with a project picked on the sheet.
    fn pick(self: *Bench) !void {
        switch (try self.versions.ask(self.root)) {
            .ask => |question| self.scene.sheet.askEngine(&self.versions, question),
            else => return error.NotAsked,
        }
        try self.harness.settle(&self.scene, 12);
    }

    fn click(self: *Bench, tag: []const u8) !void {
        const harness = &self.harness;
        try harness.open();
        harness.moveToTag(tag) catch |err| {
            std.debug.print("@{d}: cannot reach \"{s}\" ({s})\n", .{ harness.scale, tag, @errorName(err) });
            harness.close() catch {};
            return err;
        };
        try harness.press();
        try harness.release();
        self.scene.draw();
        try harness.close();
        try harness.settle(&self.scene, 2);
    }

    fn drawn(self: *Bench, tag: []const u8) !bool {
        try self.harness.open();
        const found = dvui.tagGet(tag);
        self.scene.draw();
        try self.harness.close();
        return found != null and found.?.visible;
    }

    /// Draw frames until the download is over.
    fn waitForFetch(self: *Bench) !void {
        var patience: Patience = .start(io, "the fake download");
        while (self.scene.sheet.engine) |card| {
            if (card.job == null) return;
            _ = patience.due();
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            try self.harness.settle(&self.scene, 1);
        }
    }
};

test "the engine card: nothing is asked of the network before the click, which fetches the version and hands the project over" {
    var bench: Bench = undefined;
    try bench.init(1);
    defer bench.deinit();
    const before = try store_testing.treeDigest(bench.root);
    try bench.pick();
    try expect(try bench.drawn(engine_card.card_tag));
    try expectEqual(0, bench.releases.net.asked.items.len);

    var go_on: std.atomic.Value(bool) = .init(false);
    bench.releases.net.go_on = &go_on;
    // The thread ends before the fixture goes, whatever fails here.
    errdefer go_on.store(true, .release);
    try bench.click(engine_card.get_tag);
    // While it downloads there is one button, and it stops it.
    try expect(!try bench.drawn(engine_card.get_tag));
    try expect(!try bench.drawn(engine_card.here_tag));
    try expect(try bench.drawn(engine_card.back_tag));
    try expectEqual(null, bench.versions.leave);
    go_on.store(true, .release);
    try bench.waitForFetch();

    const leave = bench.versions.leave orelse return error.NotHandedOver;
    try expectEqualStrings("1.0.0", leave.engine.version);
    try expectEqualStrings(bench.root, leave.project);
    try expectEqual(1, bench.releases.net.asked.items.len);
    try expectEqual(null, bench.scene.sheet.takeOpened());
    try expectEqualStrings(&before, &try store_testing.treeDigest(bench.root));

    // The next open asks nothing: the version is here.
    bench.versions.leave = null;
    try expect(try bench.versions.ask(bench.root) == .leave);
}

test "the engine card: this time opens the project here once, and nothing is written" {
    var bench: Bench = undefined;
    try bench.init(1);
    defer bench.deinit();
    const before = try store_testing.treeDigest(bench.root);
    try bench.pick();
    try bench.click(engine_card.here_tag);
    const opened = bench.scene.sheet.takeOpened() orelse return error.NotOpened;
    try expectEqualStrings(bench.root, opened);
    // What the frame loop asks next.
    try expect(try bench.versions.ask(opened) == .open);
    try expect(!try bench.drawn(engine_card.card_tag));
    try expectEqual(0, bench.releases.net.asked.items.len);
    try expectEqualStrings(&before, &try store_testing.treeDigest(bench.root));
    // Another run of the editor asks again.
    var later: Versions = .init(allocator, bench.releases.store());
    defer later.deinit();
    later.released = true;
    later.ours = "1.2.0";
    try expect(try later.ask(bench.root) == .ask);
}

test "the engine card: a download that fails says why and can be tried again, and Esc goes back" {
    var bench: Bench = undefined;
    try bench.init(1);
    defer bench.deinit();
    try bench.pick();
    bench.releases.net.offline = true;
    try bench.click(engine_card.get_tag);
    try bench.waitForFetch();
    try expectEqualStrings("The download failed; check the network and try again.", bench.scene.sheet.engine.?.failure.?);
    try expect(try bench.drawn(engine_card.get_tag));
    try expectEqual(null, bench.versions.leave);

    // Esc stops a download first, then leaves the card.
    bench.releases.net.offline = false;
    var go_on: std.atomic.Value(bool) = .init(true);
    bench.releases.net.go_on = &go_on;
    bench.scene.sheet.engine.?.get();
    try bench.harness.open();
    try bench.harness.pressKey(.escape);
    bench.scene.draw();
    try bench.harness.close();
    try expectEqual(null, bench.scene.sheet.engine.?.job);
    try bench.harness.open();
    try bench.harness.pressKey(.escape);
    bench.scene.draw();
    try bench.harness.close();
    try expect(bench.scene.sheet.engine == null);
    try expectEqual(null, bench.scene.sheet.takeOpened());
}

test "the engine card: where another version runs the project's own, it is the one offered and the card says why" {
    var bench: Bench = undefined;
    try bench.init(1);
    defer bench.deinit();
    try bench.releases.standIn();
    bench.versions.store = bench.releases.store();
    try bench.pick();
    try expect(try bench.drawn(engine_card.card_tag));
    var card = &bench.scene.sheet.engine.?;
    try expectEqualStrings("1.0.1", card.question.version);
    try expect(std.mem.startsWith(u8, card.get_caption, "Get zigame 1.0.1 ("));
    try expect(std.mem.indexOf(u8, card.stand_in_note.?, "1.0.1 is the same version") != null);
    // project.json goes on naming 1.0.0.
    try expect(std.mem.indexOf(u8, card.stand_in_note.?, "This project names zigame 1.0.0") != null);
    try expect(std.mem.indexOf(u8, card.here_note, "still names 1.0.0") != null);
    try expectEqual(null, card.patch_note);

    // Here and damaged: the same reason, and the same name in project.json.
    const arena = bench.releases.arena.allocator();
    const entry = (try bench.versions.store.release(arena, "1.0.0")).?.entry.?;
    try store_testing.writeProgram(try engine_store.programPath(arena, bench.releases.dir, "1.0.1", entry, store_testing.target), "\x7fELF something else");
    try bench.pick();
    card = &bench.scene.sheet.engine.?;
    try expect(card.question.damaged);
    try expect(std.mem.startsWith(u8, card.get_caption, "Get zigame 1.0.1 ("));
    try expect(std.mem.indexOf(u8, card.stand_in_note.?, "This project names zigame 1.0.0") != null);
    try expect(std.mem.indexOf(u8, card.here_note, "still names 1.0.0") != null);
}

test "the engine card: its buttons are keyboard stops, and it lints clean at 1.0 and 1.75" {
    for (ui_dump.scales) |scale| {
        for ([_]struct { name: []const u8, version: []const u8 = "1.0.0", named: ?[]const u8 = null, damaged: bool = false, patch: ?[]const u8 = null, failure: ?[]const u8 = null, fetching: bool = false }{
            .{ .name = "missing" },
            .{ .name = "patch", .patch = "1.0.1" },
            .{ .name = "stand-in", .version = "1.0.1", .named = "1.0.0" },
            .{ .name = "stand-in-damaged", .version = "1.0.1", .named = "1.0.0", .damaged = true, .patch = "1.0.2" },
            .{ .name = "damaged", .damaged = true },
            .{ .name = "failed", .failure = "The download failed; check the network and try again." },
            .{ .name = "fetching", .fetching = true },
        }) |state| {
            var bench: Bench = undefined;
            try bench.init(scale);
            defer bench.deinit();
            var go_on: std.atomic.Value(bool) = .init(false);
            defer go_on.store(true, .release);
            // A path of no real machine, and the real 1.0.0's size.
            bench.scene.sheet.askEngine(&bench.versions, .{
                .project = "/home/player/games/Sky-Climb",
                .version = state.version,
                .bytes = 219_324_992,
                .named = state.named,
                .patch = state.patch,
                .damaged = state.damaged,
            });
            const card = &bench.scene.sheet.engine.?;
            card.failure = state.failure;
            // Both have a line of their own.
            try expectEqual(state.named != null, card.stand_in_note != null);
            try expectEqual(state.patch != null, card.patch_note != null);
            if (state.fetching) {
                bench.releases.net.go_on = &go_on;
                card.get();
                // The fake download holds before its last byte; from there
                // the counts are the real 1.0.0's.
                const watch = &card.job.?.watch;
                var patience: Patience = .start(io, "the fake download's first bytes");
                while (watch.progress().received == 0) {
                    _ = patience.due();
                    try std.Io.sleep(io, .fromMilliseconds(1), .awake);
                }
                watch.tellTotal(219_324_992);
                watch.tellReceived(87_500_000);
            }
            try bench.harness.settle(&bench.scene, 12);

            var dump = try ui_dump.captureUi(allocator, &bench.harness, &bench.scene, .{ .pane = .welcome, .scale = scale });
            defer dump.deinit();
            var findings = try dump.lint(allocator, .{});
            defer findings.deinit();
            for (findings.items) |finding| {
                std.debug.print("engine card {s} @{d}: {s}:{d} {s}: {s}\n", .{ state.name, scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            }
            try expectEqual(0, findings.items.len);
            try writePicture(&bench.harness, state.name);

            // Tab reaches every button there is.
            var reached: std.EnumSet(enum { get, here, back }) = .empty;
            for (0..4) |_| {
                try bench.harness.open();
                try bench.harness.pressKey(.tab);
                bench.scene.draw();
                try bench.harness.close();
                const focused = focusedWidget(&bench.harness) orelse continue;
                inline for (.{ .{ engine_card.get_tag, .get }, .{ engine_card.here_tag, .here }, .{ engine_card.back_tag, .back } }) |pair| {
                    if (bench.harness.window().tags.get(pair[0])) |tag| if (tag.id.asU64() == focused) reached.insert(pair[1]);
                }
            }
            try expectEqual(@as(usize, if (state.fetching) 1 else 3), reached.count());
        }
    }
}

fn focusedWidget(harness: *harness_mod.Harness) ?u64 {
    const panel = harness.window().subwindows.focused() orelse return null;
    const id = panel.focused_widget_id orelse return null;
    return id.asU64();
}

/// For a person to look at (`.zig-cache/ui-review/`).
fn writePicture(harness: *harness_mod.Harness, name: []const u8) !void {
    const headless = @import("../gpu/headless.zig");
    const pixels = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
    defer allocator.free(pixels);
    var path_buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/ui-review/engine-card-{s}-{d:.2}.png", .{ name, harness.scale });
    try ui_dump.writeShot(allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, path);
}
