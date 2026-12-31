//! **The commands typed in the composer or the log drawer's console**: the built-ins
//! (`/test`, `/events`, `/replays`, `/ui-dump`, ...) and every `/` ops door
//! (`slash_commands.run`), with their answers and approval cards.
//!
//! Methods of `ChatPane`, re-declared on it (`chat_pane.zig`), so `pane.name()` works as before.

const std = @import("std");

/// The platform's primary modifier in a hint: `Cmd` on macOS, `Ctrl` elsewhere.
const mod_name = @import("shortcuts.zig").primary_name;
const dvui = @import("dvui");
const mentions = @import("mentions.zig");
const slash_commands = @import("slash_commands.zig");
const chat_turbo = @import("chat_turbo.zig");
const chat_log = @import("chat_log.zig");
const approval_text = @import("approval_text.zig");
const permissions = @import("../project/permissions.zig");
const permission_ops = @import("../ops/permission_ops.zig");
const harness_cards = @import("harness_cards.zig");
const help = @import("../knowhow/help.zig");
const about = @import("../knowhow/about.zig");
const features = @import("../project/features.zig");
const console_mod = @import("console.zig");
const Session = @import("../ops/ops.zig").Session;
const checkpoint_ops = @import("../ops/checkpoint_ops.zig");
const ThisComputer = @import("../ops/this_computer.zig");
const api = @import("../ops/api.zig");
const picture_errors = @import("../ops/picture_errors.zig");
const log = @import("../util/log.zig").scoped(.chat);
const chat_pane = @import("chat_pane.zig");
const theme_dvui = @import("theme_dvui.zig");
const history_cards = @import("history_cards.zig");
const tip_line = @import("tip_line.zig");
const tour_steps = @import("tour_steps.zig");
const GitCard = @import("git_card.zig").GitCard;
const feature_find = @import("feature_find.zig");
const ChatPane = chat_pane.ChatPane;
const HistorySheet = chat_pane.HistorySheet;
const Followup = chat_pane.Followup;
const composer_bytes = chat_pane.composer_bytes;

/// `/ui-dump`, two frames on: dvui fills the widget capture during the
/// frame AFTER the one that armed it, and the list is only complete once
/// that frame has ended — so the read happens at the top of the next one,
/// where dvui's tracking maps still hold the captured frame's tags and min
/// sizes (they drop an entry only after a frame that did not use it).
pub fn pollUiDump(self: *ChatPane) void {
    const note = self.ui_dump.poll(self.allocator, dvui.currentWindow(), self.session.project.root) catch |err| {
        self.convo.appendSystemFmt("/ui-dump failed: {s}", .{@errorName(err)}) catch {};
        return;
    } orelse return;
    defer self.allocator.free(note);
    // `appendSystemOwned`, not `appendSystem`: the plain one BORROWS the
    // slice, and this one is freed on the way out of this function.
    self.convo.appendSystemOwned(note) catch |err| log.err("could not show the ui dump: {s}", .{@errorName(err)});
}

/// Open the card about Git, and say why: a command needs the history, and there is no Git
/// that works.
fn bringGitUp(self: *ChatPane) []const u8 {
    self.queue(.{ .git_setup = .show });
    return if (self.git_card.fault == null)
        "There is no history yet: it needs Git, a free program. The card about it is open."
    else
        "The history needs a Git that works. The card about it is open.";
}

/// `/undo` in a project without a history: what `/history` says there, and the way to one.
fn nothingToUndo(self: *ChatPane) ![]const u8 {
    if (self.session.history_start.busy()) return "Nothing to undo yet: this project's history is beginning.";
    if (GitCard.isNeeded(self)) return bringGitUp(self);
    return self.convo.ownFmt("Nothing to undo: {s}. /history has the button that starts one.", .{self.history_problem});
}

/// Run `command` and show its result as a system note. Two of them answer
/// with a **card** instead — the test run and the events peek carry rows
/// and buttons a note cannot — so they run before the note path.
pub fn runCommand(self: *ChatPane, command: mentions.ParsedCommand) void {
    const before = self.convo.count();
    defer readFromStart(self, before);
    switch (command) {
        .run_tests => |filter| return self.runTests(filter),
        .events => |kind| return self.showEvents(kind),
        .replays => return self.showReplays(),
        // The sign-in says in its own notes and console card how it went.
        .login => return self.signInAgain(),
        else => {},
    }
    const note = self.executeCommand(command) catch |err| {
        log.err("command failed: {s}", .{@errorName(err)});
        self.convo.appendSystemFmt("command failed: {s}", .{@errorName(err)}) catch {};
        return;
    };
    showNote(self, command, note) catch |err| log.err("could not show the command result: {s}", .{@errorName(err)});
}

/// What `command` answered: a note, or, to `/help <words>`, an answer under what was asked.
fn showNote(self: *ChatPane, command: mentions.ParsedCommand, note: []const u8) !void {
    if (command != .help or command.help.len == 0) return self.convo.appendSystem(note);
    try self.convo.appendAnswer(try self.convo.ownFmt("/help {s}", .{command.help}), note);
}

/// What a command said since entry `before` came at once: longer than the view, it is
/// read from its beginning (`transcript_scroll.Scroll.readFrom`). Not a list whose newest
/// line is its last (`/events`, `/replays`), nor a card that asks: their end is in view.
fn readFromStart(self: *ChatPane, before: usize) void {
    const entries = self.convo.entries.items;
    if (before >= entries.len) return;
    for (entries[before..]) |*entry| switch (entry.*) {
        .system, .checkpoint => {},
        else => return,
    };
    self.scroll.readFrom(before, entries.len);
}

/// The note, or the answer, `runCommand` shows. Every command-specific failure
/// (a bad checkpoint, a rejected screenshot, …) is folded into the
/// returned text; only allocation failure propagates as a Zig error.
pub fn executeCommand(self: *ChatPane, command: mentions.ParsedCommand) ![]const u8 {
    const ops = self.session.ops();
    return switch (command) {
        .play => blk: {
            ops.setPlayState(.playing) catch |err| break :blk try self.convo.ownFmt("/play failed: {s}", .{@errorName(err)});
            break :blk "Playing.";
        },
        .pause => blk: {
            ops.setPlayState(.paused) catch |err| break :blk try self.convo.ownFmt("/pause failed: {s}", .{@errorName(err)});
            break :blk "Paused.";
        },
        .stop => blk: {
            ops.setPlayState(.stopped) catch |err| break :blk try self.convo.ownFmt("/stop failed: {s}", .{@errorName(err)});
            break :blk "Stopped.";
        },
        .step => |frames| blk: {
            ops.step(frames) catch |err| break :blk try self.convo.ownFmt("/step failed: {s}", .{@errorName(err)});
            break :blk try self.convo.ownFmt("Stepped {d} frame{s}.", .{ frames, if (frames == 1) "" else "s" });
        },
        .screenshot => blk: {
            const path = self.session.defaultScreenshotPath(self.allocator) catch |err| break :blk try self.convo.ownFmt("/screenshot failed: {s}", .{@errorName(err)});
            defer self.allocator.free(path);
            // What the person sees, without a wait for light that is still on its way.
            var lacks_light = false;
            ops.screenshot(.{ .path = path, .lacks_light = &lacks_light }) catch |err| break :blk try self.convo.ownFmt("/screenshot failed: {s}", .{picture_errors.words(err)});
            self.noteScreenshot(path);
            break :blk try self.convo.ownFmt("Screenshot: {s}", .{path});
        },
        .check => blk: {
            const result = ops.check(self.allocator) catch |err| break :blk try self.convo.ownFmt("/check failed: {s}", .{@errorName(err)});
            defer Session.freeCheckResult(self.allocator, result);
            if (result.diagnostics.len == 0) break :blk "check: ok";
            var report: std.Io.Writer.Allocating = .init(self.convo.arena.allocator());
            try report.writer.print("check: {d} issue{s}\n", .{ result.diagnostics.len, if (result.diagnostics.len == 1) "" else "s" });
            for (result.diagnostics) |diag| {
                if (diag.path) |path|
                    try report.writer.print("- {s}:{d}: {s}: {s}\n", .{ path, diag.line orelse 0, @tagName(diag.severity), diag.message })
                else
                    try report.writer.print("- {s}: {s}\n", .{ @tagName(diag.severity), diag.message });
            }
            break :blk report.written();
        },
        .undo => blk: {
            const result = self.session.undoLastCheckpoint(self.allocator) catch |err| {
                if (self.history_missing) break :blk try nothingToUndo(self);
                const reason: []const u8 = switch (err) {
                    error.NotAnAgentCheckpoint => "the last commit is not an agent checkpoint",
                    error.FileInTheWay => checkpoint_ops.in_the_way_of_undo,
                    error.GitFailed => "git could not revert it (see the log drawer)",
                    else => @errorName(err),
                };
                break :blk try self.convo.ownFmt("/undo failed: {s}", .{reason});
            };
            defer Session.freeUndoResult(self.allocator, result);
            self.latest_checkpoint = null;
            tip_line.noteUndo(self);
            const subject = if (std.mem.startsWith(u8, result.subject, Session.checkpoint_prefix)) result.subject[Session.checkpoint_prefix.len..] else result.subject;
            break :blk try self.convo.ownFmt("Undone — \"{s}\" ({d} file{s} reverted, scene reloaded){f}", .{
                subject,
                result.files_changed,
                if (result.files_changed == 1) "" else "s",
                history_cards.AsideNote{ .note = result.aside.note },
            });
        },
        .ui_dump => blk: {
            self.ui_dump.arm();
            break :blk "Capturing this frame's widget tree...";
        },
        .clear => blk: {
            self.convo.clear();
            chat_log.forget(self.allocator, &self.session.project);
            self.streaming_index = null;
            self.newest_thinking = null;
            self.latest_checkpoint = null;
            self.test_card = null;
            self.latest_recording = null;
            self.latest_script_card = null;
            self.closeScriptSheet();
            self.closeDocument();
            self.script_errors.reset();
            // An empty chat offers the project's prompts again, as the
            // file says NOW.
            self.loadPrompts();
            break :blk "Chat cleared.";
        },
        .new => |name| blk: {
            const spawn_name = if (name.len > 0) name else "Entity";
            const entity = ops.spawn(.{ .name = spawn_name }) catch |err| break :blk try self.convo.ownFmt("/new failed: {s}", .{@errorName(err)});
            break :blk try self.convo.ownFmt("Spawned \"{s}\" (#{d}).", .{ spawn_name, entity });
        },
        .assets => |filter| blk: {
            // The sheet lives over the PICTURE (it is about what the scene
            // shows), so the chat asks for it and `Shell.update` hands the
            // request to the preview — the same pointer-passing the Keep
            // card and the recording offer use.
            self.assets_request = .{};
            theme_dvui.fillField(&self.assets_request.?.filter, filter);
            break :blk "Assets: every file in the project, over the preview.";
        },
        .input => |filter| blk: {
            // Same handoff as `/assets`: the sheet lives over the PICTURE,
            // so the chat asks and `Shell.update` hands it over.
            self.sheet_request = .{ .which = .input };
            theme_dvui.fillField(&self.sheet_request.?.filter, filter);
            break :blk "Input: every action and what pushes it, over the preview.";
        },
        .features => |words| blk: {
            self.sheet_request = .{ .which = .features };
            theme_dvui.fillField(&self.sheet_request.?.filter, words);
            break :blk "What zigame can do, over the preview.";
        },
        .settings => blk: {
            self.sheet_request = .{ .which = .settings };
            break :blk "Settings: this computer's, and this project's.";
        },
        .accounts => blk: {
            self.sheet_request = .{ .which = .accounts };
            break :blk "Your accounts with each agent, in Settings: sign in, sign out, add another.";
        },
        .theme => blk: {
            self.sheet_request = .{ .which = .theme };
            break :blk "Game theme: choose a preset or edit colours, fonts and sizes.";
        },
        .style => blk: {
            self.sheet_request = .{ .which = .style };
            break :blk "Art style: pick a look by its swatch; the whole game is dressed in it, and Undo takes it back.";
        },
        .camera => blk: {
            self.sheet_request = .{ .which = .camera };
            break :blk "Camera views: " ++ mod_name ++ "+1..9 goes to one, Ctrl+Shift+1..9 saves the view you are looking at.";
        },
        .prefabs => blk: {
            self.sheet_request = .{ .which = .prefabs };
            break :blk "Prefabs: drag one onto the picture to add it, or make one from what is selected.";
        },
        .sounds => blk: {
            self.sheet_request = .{ .which = .sounds };
            break :blk "Sound designer: pick a preset or a mood, Play to hear it, Save to keep it in assets/.";
        },
        .graph => blk: {
            self.sheet_request = .{ .which = .graph };
            break :blk "State graph: the selected character's machine. Press Play to watch it light up.";
        },
        .screens => blk: {
            self.sheet_request = .{ .which = .screens };
            break :blk "Choose a screen to edit. Changes are saved when switching files.";
        },
        .scenes => blk: {
            self.sheet_request = .{ .which = .scenes };
            break :blk "Scenes: open one, load one under the open scene, pick the start scene, or make a new one.";
        },
        .publish => blk: {
            self.sheet_request = .{ .which = .publish };
            break :blk "Publish: bump the version, build a release, then upload it to itch.io.";
        },
        .upgrade => blk: {
            self.sheet_request = .{ .which = .upgrade };
            break :blk "Upgrade: try this project on this zigame on a copy, see every difference, then take it or leave it.";
        },
        .history => |filter| blk: {
            // An empty list helps nobody: the card that brings Git does.
            if (GitCard.isNeeded(self)) break :blk bringGitUp(self);
            var sheet: HistorySheet = .{ .tab = .checkpoints };
            sheet.search.set(filter);
            self.sheet = sheet;
            if (self.history_problem.len > 0) break :blk self.history_problem;
            break :blk try self.convo.ownFmt("History: {s}{d} checkpoint{s} on {s}.", .{
                if (self.history.older) "the newest " else "",
                self.history.rows.len,
                if (self.history.rows.len == 1) "" else "s",
                self.history.branch,
            });
        },
        .versions => blk: {
            self.sheet = .{ .tab = .versions };
            // The counts below are read NOW, so the lists have to exist now.
            self.ensureSideLists();
            break :blk try self.convo.ownFmt("{d} named version{s} and {d} fork{s}.", .{
                self.versions.len,
                if (self.versions.len == 1) "" else "s",
                self.forks.len,
                if (self.forks.len == 1) "" else "s",
            });
        },
        // They answer with a card of their own (`runCommand` routes them
        // before this switch); listing them keeps it exhaustive.
        .run_tests, .events, .replays, .login => "",
        .tour => |words| blk: {
            self.tour_requested = tour_steps.Request.parse(words) orelse meant: {
                // Not a name of the tour's own: the feature the words mean.
                const found = feature_find.find(tour_steps.list(), words);
                if (found.count > 0) break :meant .{ .feature = found.buffer[0] };
                break :blk try self.convo.ownFmt(
                    "There is no tour of \"{s}\". /tour shows the window; /tour making, playing, agent or sharing shows what zigame can do.",
                    .{words},
                );
            };
            break :blk "The tour: Enter or the arrow keys step through it, Esc closes it.";
        },
        .help => |asked| if (asked.len == 0)
            try self.commandListText("New here? /features shows what zigame can do, /tour shows the window. Looking for something? /help and a word: /help trailer.")
        else
            try helpText(self, asked),
        .unknown => |name| try self.convo.ownFmt("Unknown command: /{s}. To look it up: /help {s}. All the commands: /help.", .{ name, name }),
    };
}

/// `/help <words>`: where that is in zigame, what it needs and whether this
/// computer has it (`knowhow/help.zig`), with a link that shows it. The agent is
/// not asked: it costs nothing.
fn helpText(self: *ChatPane, asked: []const u8) ![]const u8 {
    const computer: ThisComputer = .of(self.session);
    const text = try help.answer(self.allocator, .chat, asked, computer.here());
    defer self.allocator.free(text);
    if (about.isOverview(asked)) {
        // The chat opens a long answer at its beginning (`readFromStart`), so the way
        // to all of it stands under the first sentence and not after the last one.
        const first = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
        return self.convo.ownFmt("{s}\n\n[See the whole list]({s})\n{s}", .{ text[0..first], features.list_link, text[first..] });
    }
    // Under the row that answers, over the ones that are near it.
    const end = std.mem.indexOf(u8, text, "\nAlso:\n") orelse text.len;
    var first: [1]*const features.Feature = undefined;
    const rows = features.rowsIn(text[0..end], &first);
    if (rows.len == 0) return self.convo.own(text);
    return self.convo.ownFmt("{s}\n[Show me]({s}{s})\n{s}", .{ text[0..end], features.show_link, rows[0].key, text[end..] });
}

/// `/test [filter]`: run the project's play tests through `ops.runTests` —
/// no agent turn, no API cost — and show the answer as a card. A run that
/// passes after a failing one of the SAME suite turns that card green
/// rather than appending a second one, so the reader's eye stays where it
/// already is (`harness_cards.flipsInPlace`).
///
/// The suite runs off the frame (`ops/tests_background.zig`) and its card
/// comes when it is done (`pumpTests`); in line only where it cannot.
pub fn runTests(self: *ChatPane, filter: []const u8) void {
    switch (self.session.play_tests.jobs.startForPerson(self.session, .{ .filter = filter })) {
        .in_line => {
            const result = self.session.ops().runTests(self.allocator, .{ .filter = filter });
            defer if (result) |cases| Session.freeTestRunResult(self.allocator, cases) else |_| {};
            return showTestRun(self, result, filter);
        },
        .busy => self.convo.appendSystem("The play tests are already running.") catch {},
        .started => {
            // A red card of the same suite turns green where it stands.
            if (self.test_card == null) self.convo.appendSystem("Running the play tests…") catch {};
        },
    }
    self.stick_to_bottom = true;
}

/// Each frame: the card of a suite that has finished.
pub fn pumpTests(self: *ChatPane) void {
    const answer = self.session.play_tests.jobs.takePerson() orelse return;
    defer answer.deinit(self.session);
    showTestRun(self, answer.result, answer.filter);
}

fn showTestRun(self: *ChatPane, answer: api.Error!api.TestRunResult, filter: []const u8) void {
    const result = answer catch |err| {
        self.convo.appendSystemFmt("/test failed: {s} (see the log drawer)", .{@errorName(err)}) catch {};
        self.stick_to_bottom = true;
        return;
    };
    self.stick_to_bottom = true;
    if (result.ok() and result.passed > 0) tip_line.noteTestsPassed(self);

    if (self.test_card) |index| {
        if (self.convo.testRunAt(index)) |card| {
            if (harness_cards.flipsInPlace(card, result, filter)) {
                self.convo.markTestRunPassed(index, result) catch |err| {
                    log.err("test card not updated: {s}", .{@errorName(err)});
                };
                return;
            }
        }
    }
    // Its count comes first, then what failed.
    defer if (self.test_card) |index| self.scroll.readFrom(index, index + 1);
    self.test_card = self.convo.appendTestRun(result, filter) catch |err| blk: {
        log.err("test card not shown: {s}", .{@errorName(err)});
        break :blk null;
    };
}

/// `/events [kind]`: the last events as the human's window into what the
/// agent sees through the `events` tool.
pub fn showEvents(self: *ChatPane, kind: []const u8) void {
    self.stick_to_bottom = true;
    const records = self.session.ops().events(self.allocator, .{
        .kind = kind,
        .max = harness_cards.max_event_rows,
    }) catch |err| {
        self.convo.appendSystemFmt("/events failed: {s}", .{@errorName(err)}) catch {};
        return;
    };
    defer Session.freeEventRecords(self.allocator, records);
    if (records.len == 0) {
        if (kind.len > 0) {
            self.convo.appendSystemFmt("no {s} events yet", .{kind}) catch {};
        } else {
            self.convo.appendSystem("no events yet — press Play") catch {};
        }
        return;
    }
    self.convo.appendEvents(records, kind) catch |err| log.err("events card not shown: {s}", .{@errorName(err)});
}

/// Recording cards `/replays` shows at most — the newest ones.
pub const max_replay_cards: usize = 6;

/// **`/replays`**: the recordings in `replays/` — `ops.listReplays`, headers
/// only — as the same cards Record leaves, newest last, each with **Attach
/// to chat** and **Replay** (`ops.replay` in a second session). The click
/// door onto a recording made in an earlier session or handed over by
/// someone else; a file that cannot be read is one line with its reason.
pub fn showReplays(self: *ChatPane) void {
    self.stick_to_bottom = true;
    const summaries = self.session.ops().listReplays(self.allocator) catch |err| {
        self.convo.appendSystemFmt("/replays failed: {s}", .{@errorName(err)}) catch {};
        return;
    };
    defer Session.freeReplaySummaries(self.allocator, summaries);
    if (summaries.len == 0) {
        self.convo.appendSystem("no recordings in replays/ yet — Record on the tool bar makes one") catch {};
        return;
    }
    // The file names are timestamps, so the list's end is the newest.
    const shown = summaries[summaries.len - @min(summaries.len, max_replay_cards) ..];
    if (shown.len < summaries.len) {
        self.convo.appendSystemFmt("the newest {d} of {d} recordings:", .{ shown.len, summaries.len }) catch {};
    }
    for (shown) |summary| {
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buffer, "replays/{s}.replay", .{summary.name}) catch continue;
        if (summary.reason.len > 0) {
            self.convo.appendSystemFmt("{s}: cannot be read: {s}", .{ path, summary.reason }) catch {};
            continue;
        }
        // A listed file's rows are not counted (headers only): 0 hides them.
        self.convo.appendRecording(summary.frames, 0, path) catch |err| {
            log.err("recording card: {s}", .{@errorName(err)});
            return;
        };
    }
}

/// A recording finished on the tool bar: its card
/// (`chat_play_cards.drawRecordingCard`). Called by `Shell.update` with what
/// the preview pane's recorder wrote (the same hand-over as the Keep card).
pub fn offerRecording(self: *ChatPane, frames: u64, rows: usize, path: []const u8) void {
    self.convo.appendRecording(frames, rows, path) catch |err| {
        log.err("recording card: {s}", .{@errorName(err)});
        return;
    };
    self.latest_recording = self.convo.entries.items.len - 1;
    self.stick_to_bottom = true;
}

/// The preview's recordings, every frame: the cards draw from them, and Attach
/// to chat on the notice over the picture names one in the message box.
pub fn followRecordings(self: *ChatPane, shelf: *@import("recordings.zig").Shelf) void {
    self.recordings = shelf;
    if (shelf.takeAttach()) |item| self.insertIntoComposer(item.path);
}

/// **Replay**: re-run the recording through `ops.replay`, which loads it
/// into a **second `Session`** on the same project — so the world the
/// person is looking at is never touched and reproducing a bug costs them
/// nothing they had open. It blocks the owner thread for the run, exactly
/// as `bench` does; a recording is a few hundred headless frames.
///
/// One that another zigame made plays on that version, off the frame
/// (`ops/replay_background.zig`): its verdict comes when it is done
/// (`pumpReplay`), and until then the button on its card stops it.
///
/// This used to spawn `zigame run . --replay <file> --digest` in a console
/// card and read `DIVERGED at frame N` back out of its stdout. The op
/// answers with the frame and both digests, so there is no child process,
/// no parse, and nothing that can drift between what the CLI prints and
/// what the card says.
pub fn runReplay(self: *ChatPane, request: api.ReplayRequest) !void {
    self.stick_to_bottom = true;
    switch (self.session.replays.startForPerson(self.session, request)) {
        .started => try self.convo.appendSystemFmt("Playing {s} on the zigame that recorded it…", .{request.path}),
        .busy => try self.convo.appendSystem("Another recording is still being played: wait for it, or stop it on its card."),
        .in_line => {
            const answer = self.session.ops().replay(self.allocator, request);
            defer if (answer) |result| Session.freeReplayResult(self.allocator, result) else |_| {};
            try showReplay(self, request.path, answer);
        },
    }
}

/// `/replay` of a recording that another version plays: its card, whose
/// button is the way to stop it.
pub fn replayElsewhere(self: *ChatPane, request: api.ReplayRequest, frames: u64) !void {
    self.offerRecording(frames, 0, request.path);
    try self.runReplay(request);
}

/// Each frame: the verdict of a recording another version has played.
pub fn pumpReplay(self: *ChatPane) void {
    const answer = self.session.replays.takePerson() orelse return;
    defer answer.deinit(self.session);
    self.stick_to_bottom = true;
    const result = answer.result orelse return self.convo.appendSystemFmt("Stopped playing {s}.", .{answer.path}) catch {};
    showReplay(self, answer.path, result) catch |err| log.err("could not show a replay's verdict: {s}", .{@errorName(err)});
}

fn showReplay(self: *ChatPane, path: []const u8, answer: api.Error!api.ReplayResult) !void {
    const result = answer catch |err| {
        const reason: []const u8 = switch (err) {
            error.NotFound => "there is no such .replay file in this project",
            error.InvalidJson => "that .replay file is not one this build can read",
            error.NotSupported => "this session cannot run a replay",
            else => @errorName(err),
        };
        try self.convo.appendSystemFmt("could not replay {s}: {s}", .{ path, reason });
        return;
    };
    try self.convo.appendReplay(path, result);
}

/// **The `/` commands for the log drawer's console**:
/// the same parse and the same `runCommand` the composer
/// uses, so a command typed in either place does one thing. What it answers
/// is also echoed in the console — a note verbatim, a card and an answer as a pointer.
pub fn consoleCommands(self: *ChatPane) console_mod.CommandRunner {
    return .{ .ctx = self, .run = runConsoleCommand };
}

pub fn runConsoleCommand(ctx: *anyopaque, line: []const u8) []const u8 {
    const self: *ChatPane = @ptrCast(@alignCast(ctx));
    if (mentions.parseCommand(line) == null) return "not a / command";
    const before = self.convo.entries.items.len;
    self.runLine(line);
    self.stick_to_bottom = true;
    const entries = self.convo.entries.items;
    if (entries.len <= before) return "done";
    // The answer's first note: an ops command answers with its row and
    // then its checkpoint, and the row is what the console should echo.
    for (entries[before..]) |entry| {
        switch (entry) {
            .system => |note| return if (note.answer) "the answer is in the chat" else note.text,
            else => {},
        }
    }
    return "the answer is a card in the chat";
}

/// **One `/` line, from the composer or the console.** A built-in first —
/// they keep their names, cards and sheets — then the ops door of that name
/// (`slash_commands.zig`), then "Unknown command".
pub fn runLine(self: *ChatPane, line: []const u8) void {
    const command = mentions.parseCommand(line) orelse return;
    if (command == .unknown and self.runSlash(line, false)) return;
    self.runCommand(command);
}

/// The request-id prefix that marks an approval card as a `/` command's
/// own confirmation — answered here, never sent to the agent.
pub const slash_request_prefix = "slash:";

/// **Run `line` through the ops doors** (`slash_commands.run`) and show
/// what it did: its compact row, the `edit:` checkpoint it made (with Undo),
/// the approval card a destructive one asks through first, or the history
/// card a person-only op goes through. No agent turn in any case. False
/// when no ops door has that name.
pub fn runSlash(self: *ChatPane, line: []const u8, confirmed: bool) bool {
    const before = self.convo.count();
    defer readFromStart(self, before);
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    // Every prompt skipped: a command's own card does not come up.
    const skip_prompts = switch (self.mode) {
        .live => |agent| agent.bypassOn(),
        .demo => false,
    };
    const outcome = slash_commands.run(arena_state.allocator(), self.session, line, .{ .confirmed = confirmed, .skip_prompts = skip_prompts }) catch |err| {
        self.convo.appendSystemFmt("command failed: {s}", .{@errorName(err)}) catch {};
        return true;
    };
    self.stick_to_bottom = true;
    switch (outcome) {
        .unknown => return false,
        .done => |done| self.showSlashDone(done) catch |err| log.err("could not show the command's answer: {s}", .{@errorName(err)}),
        .confirm => |ask| askToRun(self, arena_state.allocator(), line, ask) catch |err| log.err("could not ask: {s}", .{@errorName(err)}),
        .route => |route| switch (route) {
            .plan_rollback => |target| self.queue(.{ .history_plan = .{ .target = .from(target), .action = .rollback } }),
            .return_to_latest => self.queue(.{ .history_plan = .{ .target = .from(self.history.returnTarget() orelse ""), .action = .return_to_latest } }),
            .plan_switch => |fork| self.queue(.{ .history_plan = .{ .target = .from(fork), .action = .switch_fork } }),
            .restore_aside => |id| self.queue(.{ .history_restore_aside = .from(id) }),
            .keep_card => |count| self.offerKeepChanges(count),
            .publish_sheet => self.sheet_request = .{ .which = .publish },
            .permissions_page => self.sheet_request = .{ .which = .permissions },
            .blender_card => self.openBlenderCard(),
            .agent_card => self.queue(.{ .agent_setup = .list }),
            .replay_elsewhere => |replay| self.replayElsewhere(replay.request, replay.frames) catch |err| log.err("could not show the replay: {s}", .{@errorName(err)}),
            .turn_off_bypass => turnOffBypass(self),
            .turbo => |name| if (std.ascii.eqlIgnoreCase(name, chat_turbo.off_word)) chat_turbo.turnOff(self) else {
                _ = chat_turbo.turnOn(self, if (name.len == 0) chat_turbo.default_policy else name);
            },
        },
    }
    return true;
}

/// `/bypass_permissions off`: the store's switch is off already; this
/// run's `--dangerously-skip-permissions` ends too, and the agent asks again
/// from its next prompt (a CLI started in its no-ask mode restarts when idle).
pub fn turnOffBypass(self: *ChatPane) void {
    const words = switch (if (self.mode == .live) self.mode.live.turnOffBypass() else .saved) {
        .saved => "Every permission prompt asks again in this project.",
        .later => "Every permission prompt asks again from now on. That is not saved yet: another zigame is writing the permissions, and this one tries again by itself.",
        .this_run => "Every permission prompt asks again until zigame closes. That could not be saved, so the next start skips them again: pick Ask first there too.",
    };
    self.convo.appendSystem(words) catch |err| log.err("could not say so: {s}", .{@errorName(err)});
}

/// The longest line a `/` command's card carries in its title.
const title_line_max_len = 48;

/// **A `/` command's own approval card**: "Run /destroy Cube?" over what the
/// command does. A line too long for a title, or with something in it that would
/// not show there, is whole under "Run /destroy?".
fn askToRun(self: *ChatPane, arena: std.mem.Allocator, typed: []const u8, ask: slash_commands.Confirm) !void {
    const line = std.mem.trim(u8, typed, " \t\r\n");
    const name = line[0 .. std.mem.findAny(u8, line, " \t\r\n") orelse line.len];
    const whole = try approval_text.visible(arena, line, .lines);
    const in_title = line.len <= title_line_max_len and std.mem.eql(u8, whole, line);
    const key = slash_commands.alwaysAllowKey(arena, self.session, line) catch null;
    try self.convo.append(.{ .approval = .{
        .title = if (in_title) try self.convo.own(ask.title) else try self.convo.ownFmt("Run {s}?", .{name}),
        .about = try self.convo.own(ask.detail),
        .detail = if (in_title) "" else try self.convo.own(whole),
        .always = if (key) |found| if (permissions.isRememberable(found)) try self.convo.ownFmt("every {s} call", .{found.tool}) else "" else "",
        .request_id = try self.convo.ownFmt("{s}{s}", .{ slash_request_prefix, line }),
    } });
}

/// A finished ops command: its row, then its checkpoint — the same row a
/// turn ends with, whose Undo reverts exactly this command.
pub fn showSlashDone(self: *ChatPane, done: slash_commands.Done) !void {
    try self.convo.appendSystem(try self.convo.own(done.text));
    const made = done.checkpoint orelse return;
    if (made.files_changed == 0) return;
    // Typed by the person: part of what the agent is told they just did.
    if (self.direct_edits) |edits| edits.note(done.caption);
    self.latest_checkpoint = self.convo.count();
    try self.convo.append(.{ .checkpoint = .{
        .label = try self.convo.ownFmt("{s} · {d} file{s}", .{ done.caption, made.files_changed, if (made.files_changed == 1) "" else "s" }),
        .files_changed = made.files_changed,
    } });
}

/// The approval card a `/` command raised, answered — in either mode, since
/// it asked the PERSON rather than on the agent's behalf. Allow runs the
/// command it holds; Deny changes nothing. False for any other click.
pub fn answerSlash(self: *ChatPane, followup: Followup) bool {
    const answer = switch (followup) {
        .approval => |value| value,
        else => return false,
    };
    if (answer.index >= self.convo.entries.items.len) return false;
    const approval = switch (self.convo.entries.items[answer.index]) {
        .approval => |*value| value,
        else => return false,
    };
    if (!std.mem.startsWith(u8, approval.request_id, slash_request_prefix)) return false;
    // Copied out: running the command appends entries under `approval`.
    var line_buffer: [composer_bytes]u8 = undefined;
    const typed = approval.request_id[slash_request_prefix.len..];
    const length = @min(typed.len, line_buffer.len);
    @memcpy(line_buffer[0..length], typed[0..length]);
    const line = line_buffer[0..length];
    switch (answer.choice) {
        .allow_once => {
            self.convo.replaceWithSystem(answer.index, self.convo.ownFmt("You allowed {s}", .{line}) catch "Allowed");
            _ = self.runSlash(line, true);
        },
        // **Always allow on the person's own command** means what it
        // means on the agent's card (D33 (4)): this project stops asking
        // about that tool, for the person's command and the agent alike.
        .allow_always => {
            var arena_state = std.heap.ArenaAllocator.init(self.allocator);
            defer arena_state.deinit();
            const key = slash_commands.alwaysAllowKey(arena_state.allocator(), self.session, line) catch null;
            const kept = if (key) |found| permission_ops.remember(self.session, found) else false;
            const text = if (kept)
                self.convo.ownFmt("Always allowed in this project — {s}: it no longer asks, for you or the agent (/permissions to change that)", .{key.?.tool}) catch "Always allowed"
            else
                self.convo.ownFmt("You allowed {s} (not remembered: nothing is kept on this computer)", .{line}) catch "Allowed";
            self.convo.replaceWithSystem(answer.index, text);
            _ = self.runSlash(line, true);
        },
        .deny => self.convo.replaceWithSystem(answer.index, self.convo.ownFmt("Cancelled {s}: nothing was changed", .{line}) catch "Cancelled: nothing was changed"),
        .none => {},
    }
    return true;
}

/// `opening`, then one `usage — help` line per `mentions.commands`, then the name of
/// every ops door (`slash_commands.commands`): the chat opens at the beginning of a list
/// this long (`readFromStart`), so what is worth reading first comes first.
pub fn commandListText(self: *ChatPane, opening: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(self.convo.arena.allocator());
    try out.writer.print("{s}\n\nThe chat's own commands:\n", .{opening});
    for (mentions.commands) |command| try out.writer.print("{s} — {s}\n", .{ command.usage, command.help });
    try out.writer.writeAll("\nEvery engine tool is a command too. Type / and a few letters to find one, or /<name> --help for its arguments:\n");
    for (slash_commands.commands, 0..) |command, index| {
        try out.writer.print("{s}/{s}", .{ if (index == 0) "" else ", ", command.name });
    }
    return out.written();
}

test {
    _ = @import("chat_commands_tests.zig");
}
