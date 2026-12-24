//! **Errors for humans**:
//! a runtime error marks its entity in the tree and opens the
//! read-only script view on the failing line — without taking the keyboard
//! from the game — and the view's Select, Fix it and Explain do what they say.
//! Driven through the real chat and preview panes at 1.0 and 1.75 with a real
//! mouse, linted clean; and once against a live agent host over a fake CLI,
//! where Explain has to reach the CLI as a READ-ONLY turn: the plan-mode
//! switch on its stdin before the message, the engine's tool gate closed until
//! the turn's result, and the switch back after it.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const Patience = @import("../harness/patience.zig").Patience;
const ui_dump = @import("ui_dump.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const chat_pane = @import("chat_pane.zig");
const script_sheet = @import("script_sheet.zig");
const conversation = @import("conversation.zig");
const context_mod = @import("context.zig");
const preview_pane_mod = @import("preview_pane.zig");
const agent_session = @import("agent_session.zig");
const agent = @import("../agent/agent.zig");
const stream = agent.stream;
const log_buffer = @import("../ops/log_buffer.zig");
const ops_mod = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Harness = harness_mod.Harness;
const ChatPane = chat_pane.ChatPane;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scales = [_]f32{ 1, 1.75 };

/// A script that fails on its third line, every frame it runs.
const broken_script =
    \\-- scripts/broken.lua: reads a table that is not there.
    \\function on_update(self, dt)
    \\  local target = zigame.world.find("Nobody")
    \\  target:get("Transform")
    \\end
    \\
;
const broken_line: u32 = 4;

/// A platformer with a crate whose script fails, and a project to hold it.
fn makeProject(root: []const u8, script: []const u8) !*Session {
    var project = try ops_mod.Project.createWithOptions(allocator, root, "platformer", "Errors", .{ .git = false });
    project.deinit();
    const session = try Session.open(allocator, blocking_io.io(), root);
    errdefer session.deinit();
    try session.loadDefaultScene();
    try session.project.writeFile("scripts/broken.lua", script);
    _ = try session.ops().spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{\"position\":[2,0.5,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"orange\"},\"Script\":{\"path\":\"scripts/broken.lua\",\"enabled\":true}}" });
    return session;
}

/// Both panes over the broken project, with the demo chat (no agent) and the
/// frame loop's one extra step: `pumpAgent`, which is what turns a script
/// failure into a card.
const Shell = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    scene: *ui_dump.Scene,
    harness: *Harness,

    fn init(harness: *Harness, script: []const u8) !*Shell {
        const self = try allocator.create(Shell);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        const session = try makeProject(root, script);
        errdefer session.deinit();
        self.* = .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .scene = try ui_dump.Scene.create(allocator, harness, session),
            .harness = harness,
        };
        self.scene.preview.drawer.state.open = true;
        self.scene.preview.drawer.reveal = 1;
        return self;
    }

    fn deinit(self: *Shell) void {
        self.scene.destroy();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *Shell) void {
        self.scene.chat.selection = &self.scene.preview.drawer.state.selection;
        self.scene.chat.pumpAgent();
        self.scene.draw();
        self.scene.ctx.text_input_active = self.harness.window().textInputRequested() != null;
    }

    fn settle(self: *Shell, frames: usize) !void {
        for (0..frames) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    fn tagged(self: *Shell, name: []const u8) ?dvui.TagData {
        return self.harness.window().tags.get(name);
    }

    fn clickTag(self: *Shell, tag: []const u8) !void {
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

    /// Play until the crate's script has failed and the card is up.
    fn playUntilTheError(self: *Shell) !void {
        try self.session.ops().setPlayState(.playing);
        var frames: usize = 0;
        while (self.session.scriptErrors().len == 0 and frames < 30) : (frames += 1) try self.settle(1);
        try self.settle(4);
        if (self.session.scriptErrors().len == 0) return error.NoScriptError;
    }

    fn crate(self: *Shell) context_mod.Entity {
        return self.session.findEntityByName("Crate").?;
    }

    fn expectLintClean(self: *Shell, label: []const u8) !void {
        try self.harness.open();
        try self.harness.moveTo(2, 2);
        self.draw();
        try self.harness.close();
        try self.settle(3);
        var lint = try self.harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| {
            std.debug.print("errors for humans ({s}) @{d}: {s}:{d} {s}: {s}\n", .{ label, self.harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        try expectEqual(@as(usize, 0), lint.findings.items.len);
    }

    fn newestUser(self: *Shell) ?[]const u8 {
        var index = self.scene.chat.convo.entries.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.scene.chat.convo.entries.items[index]) {
                .user => |user| return user.text,
                else => {},
            }
        }
        return null;
    }
};

const Opened = struct { harness: *Harness, shell: *Shell };

fn open(scale: f32) !Opened {
    return openWith(scale, broken_script);
}

fn openWith(scale: f32, script: []const u8) !Opened {
    const harness = try allocator.create(Harness);
    errdefer allocator.destroy(harness);
    harness.* = try harness_mod.openShared(allocator, 2560, 1440);
    errdefer harness.deinit();
    harness.scale = scale;
    const shell = try Shell.init(harness, script);
    errdefer shell.deinit();
    try shell.settle(8);
    return .{ .harness = harness, .shell = shell };
}

fn close(opened: anytype) void {
    opened.shell.deinit();
    opened.harness.deinit();
    allocator.destroy(opened.harness);
}

/// The failing line's row is inside the listing's viewport, whole.
fn expectErrorLineInView(shell: *Shell) !void {
    const line = shell.tagged(script_sheet.error_line_tag) orelse return error.NoErrorLine;
    const viewport = shell.tagged(script_sheet.viewport_tag) orelse return error.NoViewport;
    const row = line.rect;
    const view = viewport.rect;
    if (!(row.y >= view.y - 0.5 and row.y + row.h <= view.y + view.h + 0.5)) {
        std.debug.print("@{d}: the failing line at y {d}..{d} is outside the view {d}..{d}\n", .{ shell.harness.scale, row.y, row.y + row.h, view.y, view.y + view.h });
        return error.ErrorLineNotInView;
    }
}

test "a runtime error marks its entity in the tree and opens the script view on the failing line, keeping the game's keyboard" {
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const shell = opened.shell;
        try shell.playUntilTheError();

        // The view: open on its own, on the file and the line the runtime named.
        const sheet = if (shell.scene.chat.script_sheet) |*value| value else return error.NoScriptView;
        try expectEqualStrings("scripts/broken.lua", sheet.path);
        try expectEqual(@as(?u32, broken_line), sheet.line);
        try expect(!sheet.focus_on_open);
        try expectErrorLineInView(shell);
        // …and the entity is selected: outlined in the preview, in the drawer.
        try expectEqual(shell.crate(), shell.scene.preview.drawer.state.selection.primary().?);
        // It did not take the keyboard: the preview still owns the keys the
        // game is played with (no text entry holds it, and the sheet did not
        // focus itself).
        try expect(!shell.scene.ctx.text_input_active);
        try shell.expectLintClean("script view");

        // The tree: the crate's row carries the alert. (Filtered to the crate
        // first: the tree draws only the rows in view, and it is the last one.)
        try shell.clickTag(inspect_drawer.tree_filter_tag);
        try shell.harness.open();
        try shell.harness.typeText("Crate");
        shell.draw();
        try shell.harness.close();
        try shell.settle(3);
        try expect(shell.tagged(inspect_drawer.tree_script_error_tag) != null);

        // One view per play session: a second failure only adds a card.
        try shell.clickTag(script_sheet.close_tag);
        try expect(shell.scene.chat.script_sheet == null);
        try shell.settle(10);
        try expect(shell.scene.chat.script_sheet == null);

        // Stop: the list clears and the mark goes with it.
        try shell.session.ops().setPlayState(.stopped);
        try shell.settle(3);
        try expect(shell.tagged(inspect_drawer.tree_script_error_tag) == null);
    }
}

/// Whether the status strip says the game paused on an error.
fn pausedNotice(shell: *Shell) bool {
    const notice = shell.scene.preview.shownNotice() orelse return false;
    return std.mem.startsWith(u8, notice, "Paused on frame");
}

test "a new run after an error starts clean: the script view the error opened and \"Paused on frame N\" go, as they do when the scene reloads" {
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const shell = opened.shell;
        // On, as the editor turns it on when a project opens.
        try shell.session.ops().setTimeControls(.{ .pause_on_error = true });
        try shell.playUntilTheError();
        try expect(shell.scene.chat.script_sheet != null);
        try expect(pausedNotice(shell));
        const cards = shell.scene.chat.convo.entries.items.len;

        // The agent's restart, Run 9's way: Stop and Play in one frame, with
        // the cause fixed between them (the crate finds what it looks for).
        try shell.session.ops().setPlayState(.stopped);
        _ = try shell.session.ops().spawn(.{ .name = "Nobody", .components_json = "{\"Transform\":{}}" });
        try shell.session.ops().setPlayState(.playing);
        try shell.settle(10);
        try expectEqual(@as(usize, 0), shell.session.scriptErrors().len);
        try expect(shell.scene.chat.script_sheet == null);
        try expect(!pausedNotice(shell));
        // Stopped, the old note does not come back either.
        try shell.session.ops().setPlayState(.stopped);
        try shell.settle(3);
        try expect(!pausedNotice(shell));
        // The card stays in the transcript: it is what happened.
        try expect(shell.scene.chat.convo.entries.items.len >= cards);

        // The next run's first failure opens the view again, and a scene
        // reload (which stops play) ends that run too.
        try shell.session.ops().destroy(shell.session.findEntityByName("Nobody").?);
        try shell.playUntilTheError();
        try expect(shell.scene.chat.script_sheet != null);
        try expect(pausedNotice(shell));
        try shell.session.reloadScene();
        try shell.settle(3);
        try expect(shell.scene.chat.script_sheet == null);
        try expect(!pausedNotice(shell));
    }
}

test "View script on the card selects the entity; Select, Fix it and Explain on the view do what they say, with no agent behind it" {
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const shell = opened.shell;
        try shell.playUntilTheError();
        try shell.clickTag(script_sheet.close_tag);

        // The card's own button opens it again — this time from a click, so
        // it takes the keyboard and selects the entity.
        try shell.clickTag(ChatPane.view_script_tag);
        try expect(shell.scene.chat.script_sheet != null);
        try expect(shell.scene.chat.script_sheet.?.focus_on_open);
        try expectEqual(shell.crate(), shell.scene.preview.drawer.state.selection.primary().?);
        try expectErrorLineInView(shell);

        shell.scene.preview.drawer.state.select(null);
        try shell.settle(2);
        try shell.clickTag(script_sheet.select_tag);
        try expectEqual(shell.crate(), shell.scene.preview.drawer.state.selection.primary().?);

        try shell.clickTag(script_sheet.fix_tag);
        try expect(shell.scene.chat.script_sheet.?.fix_requested);

        try shell.clickTag(script_sheet.explain_tag);
        try expect(shell.scene.chat.script_sheet.?.explain_requested);
        var shown_buffer: [64]u8 = undefined;
        try expectEqualStrings(try std.fmt.bufPrint(&shown_buffer, "Explain scripts/broken.lua:{d}", .{broken_line}), shell.newestUser() orelse return error.NoExplainTurn);
        var answered = false;
        for (shell.scene.chat.convo.entries.items) |entry| switch (entry) {
            .assistant => |assistant| if (std.mem.eql(u8, assistant.text, ChatPane.demo_explain_reply)) {
                answered = true;
            },
            else => {},
        };
        try expect(answered);
        try shell.expectLintClean("after the three buttons");
    }
}

// ─── Explain against a live host: the turn cannot write ────────────────────

const fake_init =
    \\{"type":"system","subtype":"init","session_id":"fake-session-1","model":"fake-model","mcp_servers":[{"name":"zigame","status":"connected"}],"tools":["Read","mcp__zigame__spawn"]}
;
const fake_result =
    \\{"type":"result","subtype":"success","is_error":false,"result":"It asked for an entity that is not in the scene. Nothing was changed.","num_turns":1,"total_cost_usd":0.001,"duration_ms":5,"session_id":"fake-session-1"}
;

/// A `claude` stand-in that echoes (the start of) the next two stdin lines to
/// stderr, answers with a result, then echoes one more and exits.
///
/// ⚠ **Not `set /p` on Windows.** A turn with its context block is longer
/// than `cmd`'s `set /p` takes in one read, and the rest of the line is what
/// the NEXT `set /p` gets — so the third read saw the middle of the message,
/// not the mode switch after it. PowerShell reads whole lines.
fn writeEchoCli(dir: std.Io.Dir, root: []const u8) ![]u8 {
    const is_windows = builtin.os.tag == .windows;
    if (is_windows) {
        // ⚠ Not `function Echo`: PowerShell resolves an alias before a function,
        // and `echo` is `Write-Output`, so every line went to STDOUT.
        const ps1 = try std.fmt.allocPrint(allocator,
            \\[Console]::Out.WriteLine('{s}'); [Console]::Out.Flush()
            \\function Send-ToStderr($line) {{ [Console]::Error.WriteLine($line.Substring(0, [Math]::Min(150, $line.Length))); [Console]::Error.Flush() }}
            \\do {{ $l = [Console]::In.ReadLine() }} while ($l -ne $null -and $l.Contains('zigame-startup-'))
            \\Send-ToStderr $l
            \\Send-ToStderr ([Console]::In.ReadLine())
            \\[Console]::Out.WriteLine('{s}'); [Console]::Out.Flush()
            \\Send-ToStderr ([Console]::In.ReadLine())
            \\
        , .{ fake_init, fake_result });
        defer allocator.free(ps1);
        try dir.writeFile(std.testing.io, .{ .sub_path = "echo-claude.ps1", .data = ps1 });
        try dir.writeFile(std.testing.io, .{ .sub_path = "echo-claude.cmd", .data = "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0echo-claude.ps1\"\r\n" });
        return std.fs.path.join(allocator, &.{ root, "echo-claude.cmd" });
    }
    const script = try std.fmt.allocPrint(allocator, "#!/bin/sh\necho '{s}'\n" ++ stream.fake_cli_read_sh ++ "first=$l\necho \"$first\" | cut -c1-150 >&2\nread second\necho \"$second\" | cut -c1-150 >&2\necho '{s}'\nread third\necho \"$third\" | cut -c1-150 >&2\n", .{ fake_init, fake_result });
    defer allocator.free(script);
    try dir.writeFile(std.testing.io, .{ .sub_path = "echo-claude", .data = script });
    try dir.setFilePermissions(std.testing.io, "echo-claude", @fromBackingInt(@intCast(0o755)), .{});
    return std.fs.path.join(allocator, &.{ root, "echo-claude" });
}

/// The agent's stderr lines in the log, oldest first, that are JSON.
fn agentLines(out: *std.ArrayList([]u8)) !void {
    const snapshot = log_buffer.lock();
    defer snapshot.unlock();
    for (0..snapshot.len()) |index| {
        const entry = snapshot.get(index);
        if (std.mem.indexOf(u8, entry.slice(), "control_request") == null and std.mem.indexOf(u8, entry.slice(), "\"type\":\"user\"") == null) continue;
        try out.append(allocator, try allocator.dupe(u8, entry.slice()));
    }
}

test "Explain against a live agent is a read-only turn: plan mode on the CLI's stdin first, the engine's gate closed until the result, then back" {
    const harness = try allocator.create(Harness);
    defer allocator.destroy(harness);
    harness.* = try harness_mod.openShared(allocator, 2560, 1440);
    defer harness.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
    defer allocator.free(root);
    const session = try makeProject(root, broken_script);
    defer session.deinit();
    const executable = try writeEchoCli(tmp.dir, buffer[0..length]);

    const live = try agent_session.AgentSession.createWith(allocator, &session.project, .{}, .{
        .provider = .claude,
        .executable = executable,
        .version = null,
        .install_hint = agent.discover.installHint(.claude),
    });
    defer live.destroy();
    try live.setMcpUrl("http://127.0.0.1:1/mcp");
    try live.spawn();

    var preview = preview_pane_mod.PreviewPane.init(allocator, harness.device.device, harness.device.queue, harness.device.instance, &harness.overlay.renderer, session);
    defer preview.deinit();
    var chat = ChatPane.initLive(allocator, session, live);
    defer chat.deinit();
    var ctx: context_mod.Context = .{ .window = undefined, .now = 1.0, .dt = Session.fixed_dt, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 };
    const Body = struct {
        chat: *ChatPane,
        preview: *preview_pane_mod.PreviewPane,
        session: *Session,
        ctx: *context_mod.Context,
        pub fn draw(self: *@This()) void {
            self.chat.selection = &self.preview.drawer.state.selection;
            self.chat.pumpAgent();
            var root_frame = ds.windowFrame(@src()).focused(true).draw();
            var split: f32 = 0.35;
            var panes = dvui.paned(@src(), .{ .direction = .horizontal, .collapsed_size = 0, .split_ratio = &split, .handle_size = 4 }, .{ .expand = .both, .background = false });
            if (panes.showFirst()) self.chat.draw(self.ctx);
            if (panes.showSecond()) self.preview.draw(self.ctx);
            panes.deinit();
            root_frame.deinit();
            self.session.tick(Session.fixed_dt);
            self.ctx.now += Session.fixed_dt;
        }
    };
    var body: Body = .{ .chat = &chat, .preview = &preview, .session = session, .ctx = &ctx };
    const settle = struct {
        fn run(h: *Harness, b: *Body, frames: usize) !void {
            for (0..frames) |_| {
                try h.open();
                b.draw();
                try h.close();
            }
        }
    }.run;
    // The CLI's init: the host is ready, however long the stand-in takes to
    // start (a host that left `starting` any other way fails here).
    {
        var patience: Patience = .start(std.testing.io, "the stand-in's init");
        while (live.status == .starting) {
            try settle(harness, &body, 1);
            _ = patience.due();
            try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
        }
    }
    try expectEqual(agent_session.Status.ready, live.status);

    // The crate fails; the view opens; Explain.
    log_buffer.clear();
    try session.ops().setPlayState(.playing);
    var waited: usize = 0;
    while (chat.script_sheet == null and waited < 60) : (waited += 1) try settle(harness, &body, 1);
    try expect(chat.script_sheet != null);
    try session.ops().setPlayState(.paused);
    try settle(harness, &body, 3);
    try harness.open();
    try harness.moveToTag(script_sheet.explain_tag);
    try harness.press();
    body.draw();
    try harness.close();
    try harness.open();
    try harness.release();
    body.draw();
    try harness.close();

    // Until the result, the engine refuses every tool that writes.
    try expect(live.read_only_turn.load(.acquire));
    const gate = live.toolGate();
    try expect(gate.refuses(gate.ctx, "set_component"));

    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }
    // The three lines the CLI read, however long the stand-in takes.
    var patience: Patience = .start(std.testing.io, "the three lines the stand-in echoes");
    while (true) {
        try settle(harness, &body, 1);
        for (lines.items) |line| allocator.free(line);
        lines.clearRetainingCapacity();
        try agentLines(&lines);
        if (lines.items.len >= 3) break;
        if (patience.due()) {
            // Everything the agent said, so a CLI that wrote to the wrong stream shows.
            const snapshot = log_buffer.lock();
            defer snapshot.unlock();
            for (0..snapshot.len()) |index| std.debug.print("  log: {s}\n", .{snapshot.get(index).slice()});
        }
        try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
    }
    // What the CLI read, in order.
    try expect(std.mem.indexOf(u8, lines.items[0], "set_permission_mode") != null);
    try expect(std.mem.indexOf(u8, lines.items[0], "\"plan\"") != null);
    try expect(std.mem.indexOf(u8, lines.items[1], "\"type\":\"user\"") != null);
    // The transcript shows what was asked, not the whole prompt.
    var shown_buffer: [64]u8 = undefined;
    const shown = try std.fmt.bufPrint(&shown_buffer, "Explain scripts/broken.lua:{d}", .{broken_line});
    var asked = false;
    for (chat.convo.entries.items) |entry| switch (entry) {
        .user => |user| if (std.mem.eql(u8, user.text, shown)) {
            asked = true;
        },
        else => {},
    };
    try expect(asked);
    try expect(std.mem.indexOf(u8, lines.items[2], "set_permission_mode") != null);
    try expect(std.mem.indexOf(u8, lines.items[2], "\"default\"") != null);
    // …and the turn over, the gate is open again.
    try expect(!live.read_only_turn.load(.acquire));
    try expect(!gate.refuses(gate.ctx, "set_component"));
}

/// A script as long as a real one: the failing line is the 101st, far below
/// what the view shows before it scrolls.
fn longBrokenScript() ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    for (1..99) |number| try out.writer.print("-- line {d}: the setup a real script has above its update.\n", .{number});
    try out.writer.writeAll(broken_script[std.mem.indexOf(u8, broken_script, "function").?..]);
    for (0..60) |number| try out.writer.print("-- after {d}\n", .{number});
    return out.toOwnedSlice();
}
const long_broken_line: u32 = 101;

test "a newcomer's long script opens the view on its failing line, not at the top of the file" {
    const script = try longBrokenScript();
    defer allocator.free(script);
    for (scales) |scale| {
        const opened = try openWith(scale, script);
        defer close(opened);
        const shell = opened.shell;
        try shell.playUntilTheError();
        const sheet = if (shell.scene.chat.script_sheet) |*value| value else return error.NoScriptView;
        try expectEqual(@as(?u32, long_broken_line), sheet.line);
        try expectErrorLineInView(shell);
    }
}
