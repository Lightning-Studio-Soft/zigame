//! **The Phase 13 gate's editor half, as a test.**
//!
//! The gate reads: *a reported bug ("the enemy sometimes falls through the
//! floor") is reproduced from a replay recorded with the overlay button, the
//! collider debug draw shows why, the agent fixes it from the failing-test
//! card, and the Phase 8 play test that guards it runs on both CI runners.*
//!
//! `src/ops/gate13_tests.zig` performs that sentence through the ops; this file
//! is the half only a real frame can answer, driven through the real chat and
//! preview panes at 100 % and 175 % with a real mouse and real keys, on the
//! same game (the platformer with the walkway whose collider covers a third of
//! it, `src/ops/gate13/`):
//!
//!   - **the overlay button**: Record on the tool bar, Right held over the
//!     playing picture while the guard falls, Record again — a `.replay` in
//!     `replays/` and the recording card in the chat, whose **Replay** says it
//!     reproduced;
//!   - **watching it happen**: the log drawer's console with a watch on
//!     `Enemy.Transform.position.y` that reads below the floor once it fell;
//!   - **the failing-test card**: `/test enemy` typed into the composer, the
//!     failing case's **Select Enemy** selecting the guard, and **Fix it**
//!     carrying the assertion, the frame, the file and the event tail; after
//!     the fix (applied through the ops, the headless stand-in for the agent's
//!     paid turn) the same card turns green in place;
//!   - and, skipping by name until the D21 stream lands, the bar's collider
//!     toggle.
//!
//! **Written first (2026-09-24)**, before the console existed and before the
//! recording and test cards carried tags a mouse could aim at: the first run
//! did not compile (`unable to load 'console.zig': FileNotFound`). Once it
//! did, it was the first test ever to lint a recording card and a FAILING
//! `/test` card, and both were off: the recording card's footer measured as a
//! column against its header, and a failing case stacked its lines 2 px apart
//! (off the 4 px grid) with its buttons as a column against the fold's
//! chevron. Fixed in `chat_pane.zig` in the same commit.
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const preview_pane = @import("preview_pane.zig");
const chat_pane = @import("chat_pane.zig");
const console_mod = @import("console.zig");
const conversation = @import("conversation.zig");
const input_map = @import("../runtime/input_map.zig");
const ops_mod = @import("../ops/ops.zig");
const gate13_fixture = @import("../ops/gate13/fixture.zig");
const debug_menu = @import("debug_menu.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Harness = harness_mod.Harness;
const ChatPane = chat_pane.ChatPane;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scales = [_]f32{ 1, 1.75 };
/// Wide enough that the tool bar keeps Record on the bar at 175 % rather than
/// folding it into `⋯` (the bar's ladder).
const window_width: u32 = 2560;
const window_height: u32 = 1440;
/// The same chase the ops gate runs: Right for two seconds, then watch.
const run_frames: usize = 120;
const watch_frames: usize = 150;

/// Step 5's view: straight down over the walkway's centre, orthographic, so a
/// metre is the same number of pixels everywhere (`ortho_size` is the
/// half-height). Yaw 0 at pitch -90 puts +X to the right and +Z down.
const overhead_x: f32 = 19.5;
const overhead_z: f32 = 2;
const overhead_ortho_size: f32 = 5;
const overhead_bookmark = "{\"slot\":1,\"name\":\"Walkway\",\"position\":[19.5,20,2],\"yaw\":0,\"pitch\":-90,\"projection\":\"orthographic\",\"ortho_size\":5}";
const shot_width: usize = 1280;
const shot_height: usize = 720;
/// A one-pixel outline's two long edges across a third's inset footprint are
/// ~2 x 180 px; far fewer means the line is not there.
const outline_pixels: usize = 150;

/// The shell (chat | preview) over the gate's game, with the hand-overs
/// `Shell.update` makes between the panes every frame.
const Gate = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    scene: *ui_dump.Scene,
    harness: *Harness,
    /// What the keyboard holds, as the OS would report it.
    held: input_map.HostInput = .{},

    fn init(harness: *Harness) !*Gate {
        const self = try allocator.create(Gate);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "platformer", "Gate13", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.project.writeFile("scripts/enemy.lua", gate13_fixture.enemy_script);
        try session.project.writeFile("tests/enemy.lua", gate13_fixture.enemy_test);
        _ = try session.ops().spawn(.{ .name = "Walkway", .components_json = gate13_fixture.walkway_json });
        _ = try session.ops().spawn(.{ .name = "Enemy", .components_json = gate13_fixture.enemy_json });
        try session.ops().saveScene("scenes/main.json");
        self.* = .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .scene = try ui_dump.Scene.create(allocator, harness, session),
            .harness = harness,
        };
        self.scene.preview.device_input = &self.held;
        return self;
    }

    fn deinit(self: *Gate) void {
        self.scene.destroy();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *Gate) void {
        // What `Shell.update` hands across before the frame.
        self.scene.chat.selection = &self.scene.preview.drawer.state.selection;
        self.scene.preview.console.commands = self.scene.chat.consoleCommands();
        self.scene.draw();
        if (self.scene.preview.takeRecordingOffer()) |recording| {
            defer allocator.free(recording.path);
            self.scene.chat.offerRecording(recording.frames, recording.rows, recording.path);
        }
        self.scene.ctx.text_input_active = self.harness.window().textInputRequested() != null;
    }

    fn frame(self: *Gate) !void {
        try self.harness.open();
        self.draw();
        try self.harness.close();
    }

    fn settle(self: *Gate, frames: usize) !void {
        for (0..frames) |_| try self.frame();
    }

    fn tagged(self: *Gate, name: []const u8) ?dvui.TagData {
        return self.harness.window().tags.get(name);
    }

    fn clickTag(self: *Gate, tag: []const u8) !void {
        if (self.tagged(tag) == null) {
            std.debug.print("@{d}: nothing is tagged \"{s}\"\n", .{ self.harness.scale, tag });
            return error.NoSuchTag;
        }
        try self.harness.open();
        try self.harness.moveToTag(tag);
        try self.harness.press();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    fn typeInto(self: *Gate, tag: []const u8, text: []const u8) !void {
        try self.clickTag(tag);
        try self.harness.open();
        try self.harness.typeText(text);
        self.draw();
        try self.harness.close();
        try self.settle(2);
    }

    fn pressEnter(self: *Gate) !void {
        try self.harness.open();
        try self.harness.pressKey(.enter);
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    fn hoverPicture(self: *Gate) !void {
        const rect = self.scene.preview.content_rect orelse return error.NoPicture;
        try self.harness.open();
        try self.harness.moveTo(rect.x + rect.w / 2, rect.y + rect.h / 2);
        self.draw();
        try self.harness.close();
        try self.settle(2);
    }

    /// Right held down over the picture for `frames` frames, the way the
    /// keyboard does it: a `down`, the key reported held, then the `up`.
    fn holdRight(self: *Gate, frames: usize) !void {
        self.held.add("Right");
        try self.harness.open();
        _ = self.harness.window().addEventKey(.{ .code = .right, .mod = .none, .action = .down }) catch return error.OutOfMemory;
        self.draw();
        try self.harness.close();
        try self.settle(frames - 1);
        self.held.clear();
        try self.harness.open();
        _ = self.harness.window().addEventKey(.{ .code = .right, .mod = .none, .action = .up }) catch return error.OutOfMemory;
        self.draw();
        try self.harness.close();
    }

    fn enemyY(self: *Gate) f32 {
        const entity = self.session.findEntityByName("Enemy") orelse return std.math.nan(f32);
        return self.session.world.getComponent(entity, @import("../components/mod.zig").Transform).?.position[1];
    }

    fn expectLintClean(self: *Gate, label: []const u8) !void {
        // The pointer off every control first: a tooltip left up under the
        // last click is the design system's transient, not this layout (the
        // tool-bar chip's tooltip sits 7 px off the 4 px grid — reported to
        // dvui-ds, docs/TESTING.md → "The UI dump and lint").
        try self.harness.open();
        try self.harness.moveTo(2, 2);
        self.draw();
        try self.harness.close();
        try self.settle(3);
        var lint = try self.harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| {
            std.debug.print("gate 13 ({s}) @{d}: {s}:{d} {s}: {s}\n", .{ label, self.harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        try expectEqual(@as(usize, 0), lint.findings.items.len);
    }

    /// **Pixels the collider layer changes over each third of the walkway**
    /// (west, middle, east), from the `overhead_bookmark` through the editor's
    /// own renderer: one screenshot with the person's layers (it names none),
    /// one naming none at all, compared inside each third's footprint inset
    /// from the third's ends — so the collider's short edges, which sit on the
    /// thirds' boundaries, and the ground collider's edge at x = 15 count for
    /// neither side.
    fn outlineThirds(self: *Gate) ![3]usize {
        const on_path = ".zigame/screenshots/gate13-colliders-on.png";
        const off_path = ".zigame/screenshots/gate13-colliders-off.png";
        try self.session.ops().screenshot(.{ .path = on_path, .width = shot_width, .height = shot_height, .bookmark = "Walkway" });
        try self.session.ops().screenshot(.{ .path = off_path, .width = shot_width, .height = shot_height, .bookmark = "Walkway", .debug_draw = .{} });
        var on = try self.readShot(on_path);
        defer on.deinit(allocator);
        var off = try self.readShot(off_path);
        defer off.deinit(allocator);
        if (on.width != shot_width or off.width != shot_width) return error.WrongShotSize;

        const metres_to_px = @as(f32, @floatFromInt(shot_height)) / (2 * overhead_ortho_size);
        const inset: f32 = 0.25;
        var changed: [3]usize = .{ 0, 0, 0 };
        for (&changed, 0..) |*count_in, third| {
            const west = 15 + 3 * @as(f32, @floatFromInt(third)) + inset;
            const east = west + 3 - 2 * inset;
            // x runs east across the picture; the footprint's z (0.5..3.5, and
            // a margin for the long edges' own pixels) runs down it.
            const left: usize = @intFromFloat(@round(@as(f32, @floatFromInt(shot_width)) / 2 + (west - overhead_x) * metres_to_px));
            const right: usize = @intFromFloat(@round(@as(f32, @floatFromInt(shot_width)) / 2 + (east - overhead_x) * metres_to_px));
            const top: usize = @intFromFloat(@round(@as(f32, @floatFromInt(shot_height)) / 2 + (0.2 - overhead_z) * metres_to_px));
            const bottom: usize = @intFromFloat(@round(@as(f32, @floatFromInt(shot_height)) / 2 + (3.8 - overhead_z) * metres_to_px));
            for (top..bottom) |row| {
                for (left..right) |column| {
                    const at = (row * shot_width + column) * 4;
                    for (0..3) |channel| {
                        const a: i32 = on.rgba[at + channel];
                        const b: i32 = off.rgba[at + channel];
                        if (@abs(a - b) > 8) {
                            count_in.* += 1;
                            break;
                        }
                    }
                }
            }
        }
        return changed;
    }

    fn readShot(self: *Gate, path: []const u8) !png.Image {
        const bytes = try self.session.project.readFile(allocator, path, 64 << 20);
        defer allocator.free(bytes);
        return png.decode(allocator, bytes);
    }

    /// The newest entry of the conversation that is `kind`.
    fn newest(self: *Gate, comptime kind: std.meta.Tag(conversation.Entry)) ?usize {
        var index = self.scene.chat.convo.entries.items.len;
        while (index > 0) {
            index -= 1;
            if (self.scene.chat.convo.entries.items[index] == kind) return index;
        }
        return null;
    }

    /// How many entries of the conversation are `kind`.
    fn count(self: *Gate, comptime kind: std.meta.Tag(conversation.Entry)) usize {
        var total: usize = 0;
        for (self.scene.chat.convo.entries.items) |entry| {
            if (entry == kind) total += 1;
        }
        return total;
    }

    fn systemNotesContain(self: *Gate, needle: []const u8) bool {
        for (self.scene.chat.convo.entries.items) |entry| switch (entry) {
            .system => |note| if (std.mem.indexOf(u8, note.text, needle) != null) return true,
            else => {},
        };
        return false;
    }
};

fn open(scale: f32) !struct { harness: *Harness, gate: *Gate } {
    const harness = try allocator.create(Harness);
    errdefer allocator.destroy(harness);
    harness.* = try harness_mod.openShared(allocator, window_width, window_height);
    errdefer harness.deinit();
    harness.scale = scale;
    const gate = try Gate.init(harness);
    errdefer gate.deinit();
    try gate.settle(10);
    return .{ .harness = harness, .gate = gate };
}

fn close(opened: anytype) void {
    opened.gate.deinit();
    opened.harness.deinit();
    allocator.destroy(opened.harness);
}

// ─── Step 1: recorded with the overlay button ─────────────────────────────

test "gate 13 editor step 1: Record on the tool bar with a real mouse, Right held over the picture while the guard falls, writes a replay the chat offers" {
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;

        // Record starts a fresh Play by itself.
        try gate.clickTag(preview_pane.Tool.record.tagName().?);
        try expectEqual(@import("../ops/api.zig").PlayState.playing, gate.session.play_state);
        try gate.hoverPicture();
        try gate.holdRight(run_frames);
        try gate.settle(watch_frames);
        // It fell, in the editor as in the ops gate.
        if (!(gate.enemyY() < -0.5)) {
            std.debug.print("@{d}: the guard is at y = {d}\n", .{ scale, gate.enemyY() });
            return error.BugNotReproduced;
        }
        try gate.clickTag(preview_pane.Tool.record.tagName().?);
        try gate.settle(3);

        // The file: one recording with the key going down and coming up.
        const listed = try gate.session.ops().listReplays(allocator);
        defer Session.freeReplaySummaries(allocator, listed);
        try expectEqual(@as(usize, 1), listed.len);
        try expectEqualStrings("", listed[0].reason);
        try expect(listed[0].frames >= run_frames + watch_frames - 10);
        // …and the card that offers it.
        const card_index = gate.newest(.recording) orelse return error.NoRecordingCard;
        const card = gate.scene.chat.convo.entries.items[card_index].recording;
        try expect(std.mem.startsWith(u8, card.path, "replays/"));
        try gate.expectLintClean("recording card");
    }
}

// ─── Step 2: reproduced from it ───────────────────────────────────────────

test "gate 13 editor step 2: the recording card's Replay reproduces it in a second session" {
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;
        try gate.clickTag(preview_pane.Tool.record.tagName().?);
        try gate.hoverPicture();
        try gate.holdRight(run_frames);
        try gate.settle(watch_frames);
        try gate.clickTag(preview_pane.Tool.record.tagName().?);
        // Stopping the recording leaves the game running; pause it so "the
        // world here is untouched" is a statement about the replay alone.
        try gate.session.ops().setPlayState(.paused);
        try gate.settle(3);
        const live = gate.session.stateDigest();
        // The demo conversation the harness's chat opens with carries error
        // cards of its own; what matters is that Replay adds none.
        const error_cards = gate.count(.err);

        try gate.clickTag(chat_pane.recording_replay_tag);
        try gate.settle(3);
        if (!gate.systemNotesContain("reproduced")) {
            std.debug.print("@{d}: no \"reproduced\" note after Replay\n", .{scale});
            return error.NotReproduced;
        }
        try expectEqual(error_cards, gate.count(.err));
        // The replay ran in a second session: the world here is untouched.
        try expectEqual(live, gate.session.stateDigest());
        try gate.expectLintClean("replayed");
    }
}

// ─── Step 3: watching it fall ─────────────────────────────────────────────

test "gate 13 editor step 3: the log drawer's console watches Enemy.Transform.position.y go below the floor" {
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;
        try gate.clickTag(preview_pane.logs_toggle_tag);
        try gate.typeInto(console_mod.input_tag, "Enemy.Transform.position.y");
        try gate.clickTag(console_mod.watch_tag);
        try expectEqual(@as(usize, 1), gate.scene.preview.console.watch_count);
        const standing = std.fmt.parseFloat(f32, gate.scene.preview.console.watchText(0)) catch return error.WatchNotANumber;
        try expect(standing > 0.4);
        try gate.expectLintClean("console with a watch");

        try gate.session.ops().setPlayState(.playing);
        try gate.hoverPicture();
        try gate.holdRight(run_frames);
        try gate.settle(watch_frames);
        // Paused, the watch and the world are the same frame (a watch is read
        // while the pane draws, before that frame's tick).
        try gate.session.ops().setPlayState(.paused);
        try gate.settle(2);
        const fallen = std.fmt.parseFloat(f32, gate.scene.preview.console.watchText(0)) catch return error.WatchNotANumber;
        if (!(fallen < -0.5)) {
            std.debug.print("@{d}: the watch reads {s}\n", .{ scale, gate.scene.preview.console.watchText(0) });
            return error.WatchMissedTheFall;
        }
        // The watch reads the live world, frame by frame: it IS the number.
        try expect(@abs(fallen - gate.enemyY()) < 0.001);
    }
}

// ─── Step 4: the failing-test card ────────────────────────────────────────

test "gate 13 editor step 4: /test enemy fails on the card, Select Enemy selects the guard, and Fix it carries the assertion, the frame, the file and the tail" {
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;
        try gate.typeInto(chat_pane.composer_tag, "/test enemy");
        try gate.pressEnter();
        const card_index = gate.newest(.test_run) orelse return error.NoTestCard;
        const card = &gate.scene.chat.convo.entries.items[card_index].test_run;
        try expectEqual(@as(u32, 1), card.failed);
        const failure = card.failures[0];
        try expect(std.mem.indexOf(u8, failure.message, "the enemy fell through the floor") != null);
        try expectEqualStrings("Enemy", failure.entity_name);
        // What Fix it sends: one kind of bug report, whichever half found it.
        try expect(std.mem.indexOf(u8, failure.prompt, failure.message) != null);
        try expect(std.mem.indexOf(u8, failure.prompt, "enemy.lua") != null);
        var frame_text: [32]u8 = undefined;
        try expect(std.mem.indexOf(u8, failure.prompt, try std.fmt.bufPrint(&frame_text, "frame {d}", .{failure.frame})) != null);
        try gate.expectLintClean("failing test card");

        try gate.clickTag(ChatPane.test_select_tag);
        const selected = gate.scene.preview.drawer.state.selection.primary() orelse return error.NothingSelected;
        try expectEqual(gate.session.findEntityByName("Enemy").?, selected);

        try gate.clickTag(ChatPane.test_fix_tag);
        try expect(gate.scene.chat.convo.entries.items[card_index].test_run.failures[0].fix_requested);
    }
}

// ─── Step 5: the collider debug draw (the debug-draw stream) ──────────────

test "gate 13 editor step 5: the bar's collider toggle draws the walkway's collider over the picture" {
    // DEBUG DRAW, the picture half (the ops gate's step 5 measures the
    // same lines as vertices). The person's toggle is what the editor's own
    // renderer draws: the screenshot names no layers of its own, so it draws
    // the ones the menu turned on, from straight above the walkway.
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;

        // 1. The bug chip on the bar, then the Colliders row: real clicks,
        //    and the pane lints clean with the menu open.
        try gate.clickTag(preview_pane.Tool.debug.tagName().?);
        try gate.clickTag(debug_menu.rowTag(.colliders));
        try expect(gate.session.debug_draw.eql(.{ .colliders = true }));
        try gate.expectLintClean("debug-draw menu, colliders on");
        try gate.clickTag(preview_pane.Tool.debug.tagName().?);
        try expect(!gate.scene.preview.show_debug_menu);

        gate.session.setRenderer(gate.scene.preview.scene.sessionRenderer());
        defer gate.session.setRenderer(null);
        try gate.session.ops().setCameraBookmark(overhead_bookmark);

        // 2. The outline changes the middle third of the walkway, and not a
        //    pixel of the two outer thirds: the gap the guard walks off.
        const broken = try gate.outlineThirds();
        if (!(broken[1] > outline_pixels) or broken[0] > 0 or broken[2] > 0) {
            std.debug.print("@{d}: pixels the colliders changed, west/middle/east third: {any}\n", .{ scale, broken });
            return error.OutlineNotWhereTheColliderIs;
        }

        // 3. After the fix (step 6's `set_component`), the outline spans the
        //    whole walkway.
        const walkway = gate.session.findEntityByName("Walkway") orelse return error.NoWalkway;
        try gate.session.ops().setComponent(.{ .entity = walkway, .component = "Collider", .fields_json = gate13_fixture.fix_json });
        const fixed = try gate.outlineThirds();
        for (fixed) |changed| {
            if (!(changed > outline_pixels)) {
                std.debug.print("@{d}: after the fix, west/middle/east third: {any}\n", .{ scale, fixed });
                return error.OutlineNotWhereTheColliderIs;
            }
        }
    }
}

// ─── Step 6: the fix turns the card green in place ────────────────────────

test "gate 13 editor step 6: after the agent's fix, /test enemy turns the same card green where it was" {
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;
        try gate.typeInto(chat_pane.composer_tag, "/test enemy");
        try gate.pressEnter();
        const card_index = gate.newest(.test_run) orelse return error.NoTestCard;
        const cards_before = gate.scene.chat.convo.entries.items.len;

        // The agent's turn, headless: the one Collider field.
        const walkway = gate.session.findEntityByName("Walkway").?;
        try gate.session.ops().setComponent(.{ .entity = walkway, .component = "Collider", .fields_json = gate13_fixture.fix_json });
        try gate.session.ops().saveScene("scenes/main.json");

        try gate.typeInto(chat_pane.composer_tag, "/test enemy");
        try gate.pressEnter();
        try expectEqual(card_index, gate.newest(.test_run).?);
        try expect(gate.scene.chat.convo.entries.items[card_index].test_run.ok());
        try expectEqual(cards_before, gate.scene.chat.convo.entries.items.len);
        try gate.expectLintClean("green card");
    }
}
