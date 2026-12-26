//! **The upgrade card** (`/upgrade`) through both panes at 1.0 and 1.75:
//! the chat's `/upgrade` opens it; Try it on a copy plays the copy on both
//! engines off the frame and the card says how far it is; the report lists
//! each difference worst first with the project untouched; Take it makes the
//! one `upgrade:` checkpoint; with the project's engine not on this computer
//! nothing is fetched and the card says the report is one-sided; Stop and
//! Leave it delete the copy. A try that stopped says why and is tried again,
//! one that another zigame plays is followed, and what was put back or not
//! compared is said. Every button is a keyboard stop and the card
//! lints clean. The engines are step 1's fakes and the player starts nothing;
//! the pictures go to `.zig-cache/ui-review/upgrade-card-*.png`.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const window_keys_tests = @import("window_keys_tests.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const upgrade_card = @import("upgrade_card.zig");
const upgrade = @import("../project/upgrade.zig");
const upgrade_ops = @import("../ops/upgrade_ops.zig");
const upgrade_ops_take = @import("../ops/upgrade_ops_take.zig");
const ops_tests = @import("../ops/upgrade_ops_tests.zig");
const store_testing = @import("../package/engine_store_testing.zig");
const git = @import("../history/git.zig");
const renamed_fixture = @import("../ecs/renamed_fixture.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Fixture = window_keys_tests.Fixture;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Both panes on a project that runs on 1.0.0, this zigame calling itself
/// 1.2.0, a store of fake engines, and a player that starts nothing. Never
/// moved once made: the fixture keeps the harness's address.
const Bench = struct {
    releases: store_testing.Fixture,
    fake: ops_tests.Fake,
    harness: Harness,
    fixture: Fixture,
    folder: []u8,

    fn init(self: *Bench, scale: f32, options: struct { old_engine_here: bool = true, git: bool = false }) !void {
        try self.releases.init();
        errdefer self.releases.deinit();
        if (options.old_engine_here) _ = try self.releases.fetch("1.0.0");
        self.fake = .{ .rich = true };
        self.harness = try harness_mod.openShared(allocator, @intFromFloat(1400 * scale), @intFromFloat(900 * scale));
        errdefer self.harness.deinit();
        self.harness.scale = scale;
        self.harness.fixed_clock = true;
        self.fixture = try Fixture.init(&self.harness);
        errdefer self.fixture.deinit();
        self.folder = try self.releases.sandbox.join(&.{"upgrades"});
        const session = self.fixture.session;
        session.trusted = true;
        try session.project.setManifestKey(allocator, "engine", "\"1.0.0\"");
        session.engine_versions_host = .{ .store = self.releases.store(), .ours = "1.2.0" };
        session.upgrade_host = .{ .folder = self.folder, .player = self.fake.player(), .own_program = "/opt/zigame-1.2.0/zigame" };
        if (options.git) {
            var runner: git.Runner = .{ .io = io, .root = self.fixture.root };
            for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "config", "core.autocrlf", "false" }, &.{ "add", "-A" }, &.{ "commit", "-q", "-m", "on 1.0.0" } }) |command| {
                allocator.free(try runner.output(allocator, command));
            }
        }
    }

    fn deinit(self: *Bench) void {
        self.fixture.deinit();
        self.harness.deinit();
        self.fake.deinit();
        allocator.free(self.folder);
        self.releases.deinit();
    }

    fn card(self: *Bench) *upgrade_card.UpgradeCard {
        return &self.fixture.preview.upgrade_card;
    }

    fn state(self: *Bench) []const u8 {
        return (self.card().answer orelse return "").state;
    }

    /// `/upgrade` in the chat, handed to the preview as the shell does.
    fn openCard(self: *Bench) !void {
        try self.fixture.settle(6);
        try self.fixture.typeInComposer("/upgrade");
        try self.fixture.chord(.enter, .none);
        const request = self.fixture.chat.takeSheetRequest() orelse return error.NoSheetRequest;
        try expectEqual(.upgrade, request.which);
        self.fixture.preview.openUpgrade();
        try self.fixture.settle(4);
        try expect(self.harness.window().tags.get(upgrade_card.card_tag) != null);
    }

    fn waitFor(self: *Bench, wanted: []const u8) !void {
        var patience: Patience = .start(io, "the upgrade card's report");
        while (!std.mem.eql(u8, self.state(), wanted)) {
            _ = patience.due();
            try self.fixture.settle(1);
        }
        try self.fixture.settle(4);
    }

    /// The card's own lint findings are none, and its picture is kept.
    fn look(self: *Bench, name: []const u8) !void {
        // Only what is kept is drawn: where the GPU is the CPU a drawn frame of both
        // panes takes seconds, and a test waits through many.
        defer self.harness.drawn = false;
        try self.harness.drawPicture(&self.fixture);
        var lint = try self.harness.lintUi(&self.fixture, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!std.mem.endsWith(u8, finding.src_file, "upgrade_card.zig")) continue;
            std.debug.print("upgrade card lint {s} @{d}: {s}:{d}: {s}: {s}\n", .{ name, self.harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        try writePicture(&self.harness, name);
        try expectEqual(@as(usize, 0), ours);
        const spare = try self.spareRoom(lint.dump.frame.widgets);
        if (@abs(spare.under) > 1 or spare.over > 1) {
            std.debug.print("upgrade card {s} @{d}: {d:.1} px too many under its buttons, {d:.1} over them\n", .{ name, self.harness.scale, spare.under, spare.over });
            return error.NotItsContentsSize;
        }
    }

    /// The room, in logical px, that neither the card's words, its gaps nor
    /// its padding account for: under the buttons, which come last, and
    /// between them and the words over them.
    fn spareRoom(self: *Bench, widgets: []const ui_lint.Widget) !struct { under: f32, over: f32 } {
        const theme = ds.tokens.current;
        const tags = &self.harness.window().tags;
        const sheet = (tags.get(upgrade_card.card_tag) orelse return error.NoCard).rect;
        const button = for ([_][]const u8{ upgrade_card.done_tag, upgrade_card.take_tag, upgrade_card.stop_tag }) |tag| {
            if (tags.get(tag)) |found| break found.rect;
        } else return error.NoButtons;
        var words: f32 = 0;
        for (widgets) |widget| {
            if (!std.mem.endsWith(u8, widget.src_file, "upgrade_card.zig")) continue;
            if (!std.mem.eql(u8, widget.name, "TextLayout") and !std.mem.eql(u8, widget.name, "Label")) continue;
            words = @max(words, widget.border.y + widget.border.h);
        }
        return .{
            .under = ((sheet.y + sheet.h) - (button.y + button.h)) / self.harness.scale - theme.space_lg - 1,
            .over = button.y / self.harness.scale - words - 2 * theme.space_sm,
        };
    }

    /// Tab, a few times: which of `tags` took the keyboard.
    fn reached(self: *Bench, comptime tags: []const []const u8) !usize {
        var seen: [tags.len]bool = @splat(false);
        for (0..2 * tags.len + 2) |_| {
            try self.fixture.chord(.tab, .none);
            const panel = self.harness.window().subwindows.focused() orelse continue;
            const focused = (panel.focused_widget_id orelse continue).asU64();
            inline for (tags, 0..) |tag, index| {
                if (self.harness.window().tags.get(tag)) |found| if (found.id.asU64() == focused) {
                    seen[index] = true;
                };
            }
        }
        var count: usize = 0;
        for (seen) |was| count += @intFromBool(was);
        return count;
    }
};

test "/upgrade: the card tries the project on a copy, lists the differences worst first, and takes it as one checkpoint, at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var bench: Bench = undefined;
        try bench.init(scale, .{ .git = true });
        defer bench.deinit();
        try bench.openCard();
        try expectEqualStrings("none", bench.state());
        try bench.look("start");

        // Held on the old side, the card says how far the try is.
        var go_on: std.atomic.Value(bool) = .init(false);
        bench.fake.hold = &go_on;
        defer go_on.store(true, .release);
        try click(&bench.fixture, upgrade_card.try_tag);
        try expect(upgrade_ops.progress(bench.fixture.session) != null);
        try bench.fixture.settle(3);
        try expect(bench.harness.window().tags.get(upgrade_card.stop_tag) != null);
        try bench.look("running");
        go_on.store(true, .release);
        try bench.waitFor("reported");
        try bench.look("report");

        // Worst first, and nothing in the project has changed.
        const report = bench.card().answer.?.report.?;
        try expect(!report.one_sided);
        try expectEqual(.broken, report.differences[0].severity);
        try expectEqualStrings("jumps", report.differences[0].name);
        try expectEqual(.diverged, report.differences[1].severity);
        try expectEqualStrings("1.0.0", bench.fixture.session.project.manifest().engine);
        try expectEqual(@as(usize, 3), try bench.reached(&.{ upgrade_card.take_tag, upgrade_card.again_tag, upgrade_card.leave_tag }));

        try click(&bench.fixture, upgrade_card.take_tag);
        try expectEqualStrings("taken", bench.state());
        try expectEqualStrings("1.2.0", bench.fixture.session.project.manifest().engine);
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        var runner: git.Runner = .{ .io = io, .root = bench.fixture.root };
        const subject = try runner.output(arena_state.allocator(), &.{ "log", "-1", "--format=%s" });
        try expectEqualStrings("upgrade: 1.0.0 → 1.2.0", std.mem.trim(u8, subject, "\n"));
        try bench.fixture.settle(3);
        try bench.look("taken");

        try bench.fixture.chord(.escape, .none);
        try expect(!bench.card().open);
    }
}

test "/upgrade: on this version already, the card offers the try when something is written the old way, and else says what `zigame upgrade` answers" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var bench: Bench = undefined;
        try bench.init(scale, .{});
        defer bench.deinit();
        const session = bench.fixture.session;
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try session.project.setManifestKey(allocator, "engine", "\"1.2.0\"");
        try session.registry.register(renamed_fixture.grip);
        session.upgrade_host.chain.registry = &session.registry;
        try bench.openCard();
        try expect(bench.harness.window().tags.get(upgrade_card.try_tag) == null);
        const refused = try upgrade_ops.act(session, arena, .{});
        try expectEqualStrings("refused", refused.state);
        try expectEqualStrings("the project is already on zigame 1.2.0, and nothing in it is written the way an older one wrote it", refused.note);
        try expectEqualStrings(refused.note, bench.card().nothing.?);
        try bench.look("nothing");
        try bench.fixture.chord(.escape, .none);

        const path = try std.fs.path.join(arena, &.{ bench.fixture.root, "scripts", "hand.lua" });
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "function on_start(self) self:get(\"Clasp\").range = 1 end\n" });
        try bench.openCard();
        try bench.look("old-names");
        try click(&bench.fixture, upgrade_card.try_tag);
        try bench.waitFor("reported");
        const steps = bench.card().answer.?.report.?.steps;
        const did = steps[steps.len - 1].did;
        try expectEqualStrings("the component Clasp is called Grip since zigame 1.2.0: 1 place in 1 file", did[0]);
        try expectEqualStrings("Grip.range is called Grip.reach since zigame 1.2.0: 1 place in 1 file", did[1]);
    }
}

test "/upgrade: the card is as tall as what is in it, and a long list scrolls over buttons that stay" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var bench: Bench = undefined;
        try bench.init(scale, .{});
        defer bench.deinit();
        try bench.openCard();
        const tags = &bench.harness.window().tags;
        const short = tags.get(upgrade_card.card_tag).?.rect.h / scale;
        try expect(short < 260);

        // More differences than a card shows at once, set as the report is.
        var many: [24]upgrade.Difference = undefined;
        for (&many) |*difference| difference.* = .{ .severity = .looks, .kind = .picture, .name = "scenes/main.json", .what = "3.0% of the pixels differ, the most by 20% at 0,0" };
        bench.card().answer = .{ .state = "reported", .note = "", .from = "1.0.0", .to = "1.2.0", .report = .{ .from = "1.0.0", .to = "1.2.0", .differences = &many } };
        try bench.fixture.settle(4);
        const long = tags.get(upgrade_card.card_tag).?.rect.h / scale;
        try expect(long > 500 and long <= 600.5);
        try bench.look("long");

        // Back to a few: it lets go of the height again.
        bench.card().answer.?.report.?.differences = many[0..2];
        try bench.fixture.settle(4);
        try expect(tags.get(upgrade_card.card_tag).?.rect.h / scale < 420);
        try bench.look("few");
    }
}

test "/upgrade: with the project's engine not here nothing is fetched, the card says the report is one-sided, and Stop and Leave it delete the copy" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var bench: Bench = undefined;
        try bench.init(scale, .{ .old_engine_here = false });
        defer bench.deinit();
        try bench.openCard();
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const folder = upgrade_ops.tryFolder(bench.fixture.session, arena_state.allocator()).?;

        // Stop, while it runs: the try and its copy are gone.
        var go_on: std.atomic.Value(bool) = .init(false);
        bench.fake.hold = &go_on;
        try click(&bench.fixture, upgrade_card.try_tag);
        try bench.fixture.settle(2);
        try click(&bench.fixture, upgrade_card.stop_tag);
        try expect(upgrade_ops.progress(bench.fixture.session) == null);
        try expect(upgrade_ops.readState(arena_state.allocator(), io, folder) == null);
        try expectEqualStrings("none", bench.state());
        bench.fake.hold = null;

        try click(&bench.fixture, upgrade_card.try_tag);
        try bench.waitFor("reported");
        try expect(bench.card().answer.?.report.?.one_sided);
        try expectEqual(@as(usize, 0), bench.releases.net.asked.items.len);
        try bench.look("one-sided");

        try click(&bench.fixture, upgrade_card.leave_tag);
        try expect(!bench.card().open);
        try expect(upgrade_ops.readState(arena_state.allocator(), io, folder) == null);
        try expectEqualStrings("1.0.0", bench.fixture.session.project.manifest().engine);
    }
}

test "/upgrade: a try that stopped says what stopped it, and Try again goes on once that is seen to" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var bench: Bench = undefined;
        try bench.init(scale, .{});
        defer bench.deinit();
        const session = bench.fixture.session;
        // A file where the folder of every try goes: nothing can be made there.
        const full = try bench.releases.sandbox.join(&.{"full"});
        defer allocator.free(full);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = "" });
        const nowhere = try std.fs.path.join(allocator, &.{ full, "upgrades" });
        defer allocator.free(nowhere);
        session.upgrade_host.folder = nowhere;
        try bench.openCard();
        try click(&bench.fixture, upgrade_card.try_tag);
        try bench.waitFor("failed");
        const why = bench.card().answer.?.note;
        try expect(std.mem.startsWith(u8, why, "the try stopped: ") and std.mem.indexOf(u8, why, full) != null);
        try expect(std.mem.endsWith(u8, why, "could not be written: there is a file where its folder goes"));
        try expectEqual(@as(usize, 3), try bench.reached(&.{ upgrade_card.done_tag, upgrade_card.leave_tag, upgrade_card.again_tag }));

        session.upgrade_host.folder = bench.folder;
        try click(&bench.fixture, upgrade_card.again_tag);
        try bench.waitFor("reported");

        // One that had its copy already plays that again: a fix made in it stays.
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const folder = upgrade_ops.tryFolder(session, arena).?;
        const fixed = try std.fs.path.join(arena, &.{ folder, "copy", "fixed.txt" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fixed, .data = "" });
        var state = upgrade_ops.readState(arena, io, folder).?;
        state.failure = "the try stopped: assets/wave.wav could not be written: the disk is full";
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ folder, upgrade_ops.state_file }), .data = try std.json.Stringify.valueAlloc(arena, state, .{}) });
        bench.card().show(session);
        try bench.fixture.settle(4);
        try expectEqualStrings("failed", bench.state());
        try bench.look("failed");
        try click(&bench.fixture, upgrade_card.again_tag);
        try bench.waitFor("reported");
        try std.Io.Dir.cwd().access(io, fixed, .{});
    }
}

test "/upgrade: a try that another zigame plays is followed, and its report shown once it is through" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var bench: Bench = undefined;
        try bench.init(scale, .{});
        defer bench.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const session = bench.fixture.session;
        try bench.openCard();
        try click(&bench.fixture, upgrade_card.try_tag);
        try bench.waitFor("reported");
        try bench.fixture.chord(.escape, .none);

        // The other one has the turn, and there is no report yet.
        const folder = upgrade_ops.tryFolder(session, arena).?;
        const path = try std.fs.path.join(arena, &.{ folder, upgrade_ops.report_file });
        const report = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
        try std.Io.Dir.cwd().deleteFile(io, path);
        var turn = (try upgrade_ops_take.Turn.begin(io, arena, folder, .none)).?;
        defer turn.end(io);
        try bench.openCard();
        try expectEqualStrings("running", bench.state());
        try bench.look("elsewhere");
        const tags = &bench.harness.window().tags;
        try expect(tags.get(upgrade_card.stop_tag) == null and tags.get(upgrade_card.done_tag) != null);

        // Asked for once a second, not each frame.
        const asked = bench.card().asked_ns;
        try bench.fixture.settle(10);
        try expectEqual(asked, bench.card().asked_ns);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = report });
        turn.end(io);
        try bench.waitFor("reported");
        try expect(tags.get(upgrade_card.take_tag) != null);
    }
}

test "/upgrade: what was put back into the project comes first, and what could not be compared is no difference and is named" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var bench: Bench = undefined;
        try bench.init(scale, .{ .git = true });
        defer bench.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const session = bench.fixture.session;
        try bench.openCard();
        try click(&bench.fixture, upgrade_card.try_tag);
        try bench.waitFor("reported");
        try bench.fixture.chord(.escape, .none);
        try ops_tests.cutShortOf(arena, session, &.{"project.json"});
        try bench.openCard();
        try expectEqualStrings("reported", bench.state());
        try expectEqualStrings("zigame was closed while it was writing this upgrade into the project. Put back as before the upgrade: project.json.", bench.card().answer.?.put_back.?);
        try bench.look("put-back");

        const rows = [_]upgrade.Difference{
            .{ .severity = .missed, .kind = .picture, .name = "scenes/cave.json", .what = "neither could draw it: the scene names a model that is not there" },
            .{ .severity = .missed, .kind = .speed, .name = "bench", .what = "zigame 1.0.0 could not run it, so speed and memory are not compared: it took too long" },
        };
        bench.card().answer = .{ .state = "reported", .note = "", .from = "1.0.0", .to = "1.2.0", .differences = rows.len, .report = .{ .from = "1.0.0", .to = "1.2.0", .differences = &rows, .compared = .{ .pictures = 3, .tests = 12, .missed = rows.len } } };
        try bench.fixture.settle(4);
        try bench.look("not-compared");
    }
}

/// Click a tagged widget in one frame (press) and the next (release).
fn click(fixture: *Fixture, tag: []const u8) !void {
    const harness = fixture.harness;
    try harness.open();
    errdefer if (harness.encoder != null) harness.close() catch {};
    try harness.moveToTag(tag);
    try harness.press();
    fixture.draw();
    try harness.close();
    try harness.open();
    try harness.release();
    fixture.draw();
    try harness.close();
    try fixture.settle(2);
}

/// For a person to look at (`.zig-cache/ui-review/`).
fn writePicture(harness: *Harness, name: []const u8) !void {
    const pixels = try harness.readback(allocator);
    defer allocator.free(pixels);
    var path_buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/ui-review/upgrade-card-{s}-{d:.2}.png", .{ name, harness.scale });
    try ui_dump.writeShot(allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, path);
}
