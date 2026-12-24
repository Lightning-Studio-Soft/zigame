//! **The Phase 16 gate, as a headless scenario.** (docs/HISTORY.md, docs/TESTING.md)
//!
//! The gate reads: *the Phase 3 non-developer test, literally, on a clean
//! machine: install → sign in → "make a red ball bounce on the ground" in under
//! five minutes with at most two approval clicks; then "make it blue" while it
//! is playing; then roll back to turn two from `/history`, confirming the
//! deletion of the script the later turns added, keep it aside, fork from turn
//! four, name the fork, switch between the two, and compare them.*
//!
//! This file performs that sentence in one editor, from the first launch to the
//! comparison card, with the two sides played the way they are played live:
//!
//!   * **the person's side is real input** into the real chat and preview panes
//!     at 175 %: the first-launch tour walked with Enter, the empty
//!     chat's example-prompt chip clicked, messages typed into the composer,
//!     "Allow once" on the approval card, the "Play it" next-step chip, Stop on
//!     the tool bar, `/history` opened from the keyboard (`Ctrl+K`), its filter
//!     typed in, Roll back, Keep them aside, Fork from here and the fork's name,
//!     the Forks tab's Switch, the confirmation card's choices, Compare — every
//!     one a synthetic mouse or key on the pane harness, with the layout lint
//!     clean at each stop;
//!   * **the agent's side is a stand-in Claude Code** (`gate16/agent.zig`): the
//!     editor's own `ClaudeHost` spawns it and reads its stream-json, and every
//!     engine tool its scripted model uses is a `tools/call` over HTTP to the
//!     editor's running MCP server — the ball is spawned, coloured, given a
//!     `RigidBody` and a `Collider`, the ground laid, the scene saved (through
//!     an approval card) and checkpointed by the handlers a real turn reaches.
//!     Only the model's choices are scripted. No paid turn is spent.
//!
//! What it answers in numbers: the approval clicks turn one took (≤ 2) and its
//! wall time (< 5 min); the ball's height falling and rising while it plays;
//! red then blue pixels in the rendered picture WHILE the game plays and before
//! the "make it blue" reply has finished; the turn-two checkpoint holding the
//! colour and not the frame the game was on; the rollback deleting exactly
//! `scripts/bounce.lua` and keeping it under `.zigame/aside/`; the fork named as
//! typed at turn four's commit; the scene changing on each switch; the
//! comparison listing the script and the crate.
//!
//! The live half — a clean machine, a real install and sign-in, a real paid
//! turn — is a person's to run; docs/TESTING.md says
//! exactly what to run.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const ui_lint = @import("ui_lint.zig");
const ui_dump = @import("ui_dump.zig");
const tour = @import("tour.zig");
const chat_pane = @import("chat_pane.zig");
const agent_picker = @import("chat_model_picker.zig");
const preview_pane = @import("preview_pane.zig");
const prompt_chips = @import("prompt_chips.zig");
const turn_summary = @import("turn_summary.zig");
const conversation = @import("conversation.zig");
const history_cards = @import("history_cards.zig");
const agent_session = @import("agent_session.zig");
const stand_in = @import("gate16/agent.zig");
const ask_ops = @import("../ops/ask_ops.zig");
const agent_recipes = @import("../project/agent_recipes.zig");
const agent_mod = @import("../agent/agent.zig");
const mcp = @import("../mcp/server.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const components = @import("../components/mod.zig");
const png = @import("../image/png.zig");
const bench = @import("../harness/bench.zig");
const blocking_io = @import("../util/blocking_io.zig");
const git_process = @import("../util/git_process.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Harness = harness_mod.Harness;
const ChatPane = chat_pane.ChatPane;
const AgentSession = agent_session.AgentSession;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Wide enough for the chat, the picture and the history sheet at 175 %.
const window_width: u32 = 2560;
const window_height: u32 = 1440;
/// The gate's own limits. The time is held only where `bench.clockVerdict()`
/// trusts the clock, and printed everywhere else.
const max_approval_clicks: usize = 2;
const max_first_turn_ms: i64 = 5 * 60 * 1000;
/// How often a wait says what it is still waiting for. A wait has no
/// deadline: on a software GPU a frame of this window takes seconds, so a
/// clock could only fail a slow machine; CI's hang stop names a wait that
/// never ends, and these lines say where it stood.
const wait_report_ms: i64 = 60 * 1000;
/// The probe's render, and how many pixels of a colour count as "the ball is
/// that colour" (the ball is ~2 000 px at this size; the dark clear colour and
/// the grey ground are neither red nor blue).
const probe_width: u32 = 640;
const probe_height: u32 = 360;
const ball_pixels: usize = 200;
/// Where the agent puts the ball, and how many frames of play show a bounce.
const ball_start_y: f32 = 3;
const bounce_frames: usize = 150;

// ─── The agent's turns (the only scripted part) ─────────────────────────────

const ground_json =
    \\{"name":"Ground","components":{"Transform":{"position":[0,0,0]},"MeshRenderer":{"mesh":"plane","material":"ground"},"RigidBody":{"motion":"static"},"Collider":{"shape":"plane"}}}
;
const ball_json =
    \\{"name":"Ball","components":{"Transform":{"position":[0,3,0]},"MeshRenderer":{"mesh":"sphere"}}}
;
const bounce_script =
    \\-- scripts/bounce.lua: keeps the ball bouncing. Whenever it has come to
    \\-- rest, it gets a kick straight up.
    \\function on_update(self, dt)
    \\  local velocity = zigame.physics.velocity(self.id)
    \\  if velocity and math.abs(velocity.y) < 0.05 then
    \\    zigame.physics.set_velocity(self.id, { 0, 6, 0 })
    \\  end
    \\end
    \\
;

/// "Make a red ball bounce on the ground": a look, a ground, a sphere made red
/// and given a body and a shape, a look at the frame, the scene saved (a
/// project edit: no card since D48 — it was this journey's one), a check and a
/// checkpoint.
const turn_red_ball: stand_in.Turn = .{
    .actions = &.{
        .{ .tool = .{ .name = "list_entities" } },
        .{ .tool = .{ .name = "spawn", .arguments = ground_json } },
        .{ .tool = .{ .name = "spawn", .arguments = ball_json } },
        .{ .tool = .{ .name = "set_component", .arguments = "{\"entity\":\"$Ball\",\"component\":\"MeshRenderer\",\"fields\":{\"material\":\"red\"}}" } },
        .{ .tool = .{ .name = "set_component", .arguments = "{\"entity\":\"$Ball\",\"component\":\"RigidBody\",\"fields\":{\"motion\":\"dynamic\",\"restitution\":0.8}}" } },
        .{ .tool = .{ .name = "set_component", .arguments = "{\"entity\":\"$Ball\",\"component\":\"Collider\",\"fields\":{\"shape\":\"sphere\",\"radius\":0.5}}" } },
        .{ .tool = .{ .name = "screenshot" } },
        .{ .tool = .{ .name = "save_scene", .arguments = "{\"path\":\"scenes/main.json\"}" } },
        .{ .tool = .{ .name = "check" } },
        .{ .tool = .{ .name = "checkpoint", .arguments = "{\"summary\":\"A red ball bounces on the ground\"}" } },
    },
    .reply = "A red ball now drops onto the ground and bounces.\n\nPress Play to watch it.",
    .total_cost_usd = 0.21,
    .duration_ms = 48_300,
};

/// "make it blue", sent while the game plays: the colour, then a hold (the
/// test looks at the picture while the reply is still being written), a look
/// and a checkpoint — all while it plays.
const turn_blue: stand_in.Turn = .{
    .actions = &.{
        .{ .tool = .{ .name = "set_component", .arguments = "{\"entity\":\"$Ball\",\"component\":\"MeshRenderer\",\"fields\":{\"material\":\"blue\"}}" } },
        .hold,
        .{ .tool = .{ .name = "screenshot" } },
        .{ .tool = .{ .name = "checkpoint", .arguments = "{\"summary\":\"Made the ball blue\"}" } },
    },
    .reply = "The ball is blue now, still bouncing.",
    .total_cost_usd = 0.27,
    .duration_ms = 9_100,
};

/// "make it bounce forever": Claude's own Write tool, then the Script component.
const turn_script: stand_in.Turn = .{
    .actions = &.{
        .{ .write = .{ .path = "scripts/bounce.lua", .content = bounce_script } },
        .{ .tool = .{ .name = "set_component", .arguments = "{\"entity\":\"$Ball\",\"component\":\"Script\",\"fields\":{\"path\":\"scripts/bounce.lua\"}}" } },
        .{ .tool = .{ .name = "check" } },
        .{ .tool = .{ .name = "checkpoint", .arguments = "{\"summary\":\"The ball bounces forever\"}" } },
    },
    .reply = "Added scripts/bounce.lua: whenever the ball comes to rest it gets a kick, so it never stops.",
    .total_cost_usd = 0.35,
    .duration_ms = 14_700,
};

/// "add a green crate for it to land on".
const turn_crate: stand_in.Turn = .{
    .actions = &.{
        .{ .tool = .{ .name = "spawn", .arguments = "{\"name\":\"Crate\",\"components\":{\"Transform\":{\"position\":[1.5,0.5,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"green\"},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\"}}}" } },
        .{ .tool = .{ .name = "checkpoint", .arguments = "{\"summary\":\"Added a green crate\"}" } },
    },
    .reply = "There is a green crate beside the ball now.",
    .total_cost_usd = 0.40,
    .duration_ms = 6_200,
};

// ─── The editor ─────────────────────────────────────────────────────────────

/// The editor the way `ProjectRuntime` builds it — a Session, the agent
/// session over the stand-in CLI, the MCP server with the approve bridge and
/// the read-only gate, the shell's two panes — and the frame `Shell` draws.
const Gate = struct {
    tmp: std.testing.TmpDir,
    sandbox: []u8,
    root: []u8,
    cli_dir: []u8,
    mcp_url: []u8,
    session: *Session,
    agent: *AgentSession,
    server: *mcp.Server,
    scene: *ui_dump.Scene,
    harness: *Harness,
    model: stand_in.Model,
    /// Every "Allow once" this test pressed.
    approval_clicks: usize = 0,
    /// **A click in flight** (`click`): nothing the agent does reaches
    /// the panes until the press is released — no event folded into the chat,
    /// no mailbox call run. The stand-in's lines and the engine's question
    /// card arrive on different threads, so a card was often drawn a few
    /// frames before the tool cards that came before it, which then pushed it
    /// up the transcript between the aim and the press: the press landed on
    /// the option below ("-> Change the layout first" for "Dress it next"),
    /// or beside Submit (the plan card never came). 5 of 50 runs, 2026-10-18.
    holding: bool = false,
    /// Tool cards the stand-in prints between the NEXT click's aim and its
    /// press, or two frames before the NEXT layout check measures
    /// (`Model.interject`), then zero: how a test makes the transcript
    /// move at the worst moment on purpose.
    cards_after_aim: usize = 0,

    fn init(harness: *Harness) !*Gate {
        if (!hasGit()) return error.SkipZigTest;
        const self = try allocator.create(Gate);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const sandbox = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(sandbox);
        const root = try std.fs.path.join(allocator, &.{ sandbox, "game" });
        errdefer allocator.free(root);
        const cli_dir = try std.fs.path.join(allocator, &.{ sandbox, "cli" });
        errdefer allocator.free(cli_dir);
        try Dir.cwd().createDirPath(io, cli_dir);

        // A fresh project from the empty template — the one whose first example
        // prompt IS the gate's sentence — with git, as `zigame new` makes it.
        var project = try Project.createWithOptions(allocator, root, "empty", "Gate16", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();

        const cli = try stand_in.writeStandIn(allocator, io, cli_dir);
        var discoveries: [agent_session.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |provider, index| discoveries[index] = .{
            .provider = provider,
            // Only Claude Code is "installed": the stand-in.
            .executable = if (provider == .claude) cli else null,
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        const agent = try AgentSession.createWithAll(allocator, &session.project, .{ .provider = .claude }, discoveries);
        errdefer agent.destroy();

        const server = try mcp.Server.start(allocator, .{
            .port = 0,
            .io = io,
            .project_dir = session.project.root,
            .approve = agent.approveHandler(),
            .gate = agent.toolGate(),
        }, session.threadSafeOps());
        errdefer {
            session.mailbox.close();
            server.stop();
        }
        const mcp_url = try server.url(allocator);
        errdefer allocator.free(mcp_url);
        try agent.setMcpUrl(mcp_url);

        self.* = .{
            .tmp = tmp,
            .sandbox = sandbox,
            .root = root,
            .cli_dir = cli_dir,
            .mcp_url = mcp_url,
            .session = session,
            .agent = agent,
            .server = server,
            .scene = try ui_dump.Scene.create(allocator, harness, session),
            .harness = harness,
            .model = .{ .allocator = allocator, .io = io, .dir_path = cli_dir, .project_root = root, .mcp_url = mcp_url },
        };
        // The live chat, over the agent session, where the dump scene has its
        // scripted demo.
        self.scene.chat.deinit();
        self.scene.chat = ChatPane.initLive(allocator, session, agent);
        // The shell's own hand-overs: the `.window` chords (`Ctrl+K`) and the
        // sheets a `/` command asks for.
        self.scene.claim_window_keys = true;
        self.scene.hand_over = true;
        // Screenshots — the agent's and the probe's — through the preview's
        // renderer, as the editor wires it.
        session.setRenderer(self.scene.preview.scene.sessionRenderer());
        try agent.spawn();
        return self;
    }

    fn deinit(self: *Gate) void {
        // Let go of everything the model's thread could be waiting on — the
        // stand-in's next file, an approval card, a mailbox call — then collect it.
        var stop_dir = Dir.cwd().openDir(io, self.cli_dir, .{}) catch null;
        if (stop_dir) |*dir| {
            dir.writeFile(io, .{ .sub_path = stand_in.stop_file, .data = "stop" }) catch {};
            dir.close(io);
        }
        self.agent.host.claude.pending.cancelAll();
        self.session.mailbox.close();
        self.model.abandon();
        self.session.setRenderer(null);
        self.scene.destroy();
        self.agent.destroy();
        self.server.stop();
        self.session.deinit();
        allocator.free(self.mcp_url);
        allocator.free(self.cli_dir);
        allocator.free(self.root);
        allocator.free(self.sandbox);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    /// One frame of the editor: `ProjectRuntime.pump` (the mailbox, the
    /// watcher, the agent's events), `Shell.update`'s hand-overs, `Shell.draw`.
    pub fn draw(self: *Gate) void {
        if (!self.holding) {
            _ = self.session.pump();
            self.scene.chat.pumpAgent();
        }
        self.scene.chat.selected_entity = self.scene.preview.drawer.selectionLabel();
        self.scene.chat.direct_edits = &self.scene.preview.direct_edits;
        self.scene.chat.selection = &self.scene.preview.drawer.state.selection;
        self.scene.preview.console.commands = self.scene.chat.consoleCommands();
        if (self.scene.preview.takeKeepOffer()) |count| self.scene.chat.offerKeepChanges(count);
        self.scene.draw();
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

    fn hasTag(self: *Gate, name: []const u8) bool {
        return self.harness.window().tags.get(name) != null;
    }

    fn clickTag(self: *Gate, tag: []const u8) !void {
        if (!self.hasTag(tag)) {
            std.debug.print("gate 16 @{d}: nothing is tagged \"{s}\"\n", .{ self.harness.scale, tag });
            return error.NoSuchTag;
        }
        try self.click(.{ .tag = tag });
    }

    /// Click the visible widget showing exactly `text` (the design system's
    /// buttons carry no tag of their own); the newest when several do.
    fn clickText(self: *Gate, text: []const u8) !void {
        try self.click(.{ .text = text });
    }

    /// What a click aims at: a tagged widget, or the newest visible widget
    /// showing exactly this text.
    const Aim = union(enum) { tag: []const u8, text: []const u8 };

    /// A target's rectangle, in physical pixels.
    const Spot = struct { x: f32, y: f32, w: f32, h: f32 };

    /// How many times a click re-aims at a target that moved before it says so.
    const max_aims: usize = 30;

    /// **A click that lands on what it aimed at.** From the first measure to
    /// the release the agent is held off the panes (`holding`), so nothing can
    /// arrive and move the target; and the press waits until the target
    /// measured the same in two frames with the pointer already on it, so a
    /// layout still settling from a card that came just before the hold is
    /// waited out. The pointer rests two frames before the press (a tooltip
    /// under the last click must not take it). Then the agent goes on.
    fn click(self: *Gate, aim: Aim) !void {
        self.holding = true;
        self.pressAimed(aim) catch |err| {
            self.holding = false;
            return err;
        };
        self.holding = false;
        try self.settle(3);
    }

    fn pressAimed(self: *Gate, aim: Aim) !void {
        try self.settle(2);
        var spot = try self.locate(aim);
        try self.afterAim();
        var aims: usize = 1;
        while (true) : (aims += 1) {
            try self.harness.open();
            try self.harness.moveTo(spot.x + spot.w / 2, spot.y + spot.h / 2);
            self.draw();
            try self.harness.close();
            try self.settle(1);
            const again = try self.locate(aim);
            if (std.meta.eql(again, spot)) break;
            if (aims == max_aims) {
                std.debug.print("gate 16 @{d}: {s} \"{s}\" never held still for a click\n", .{ self.harness.scale, @tagName(aim), aimName(aim) });
                return error.TargetNeverStill;
            }
            spot = again;
        }
        try self.harness.open();
        try self.harness.press();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.release();
        self.draw();
        try self.harness.close();
    }

    fn aimName(aim: Aim) []const u8 {
        return switch (aim) {
            .tag, .text => |name| name,
        };
    }

    /// Where the target is after one more frame.
    fn locate(self: *Gate, aim: Aim) !Spot {
        switch (aim) {
            .tag => |name| {
                try self.frame();
                const found = self.harness.window().tags.get(name) orelse {
                    std.debug.print("gate 16 @{d}: nothing is tagged \"{s}\"\n", .{ self.harness.scale, name });
                    return error.NoSuchTag;
                };
                if (!found.visible) return error.TagNotVisible;
                return .{ .x = found.rect.x, .y = found.rect.y, .w = found.rect.w, .h = found.rect.h };
            },
            .text => |text| {
                var lint = try self.harness.lintUi(self, allocator);
                defer lint.findings.deinit();
                defer lint.dump.deinit();
                var found: ?ui_lint.Rect = null;
                for (lint.dump.frame.widgets) |widget| {
                    if (widget.visible and std.mem.eql(u8, widget.text, text)) found = widget.physical;
                }
                const rect = found orelse {
                    std.debug.print("gate 16 @{d}: nothing shows \"{s}\"\n", .{ self.harness.scale, text });
                    return error.NoSuchText;
                };
                return .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
            },
        }
    }

    /// The test's own disturbance, when it asked for one (`cards_after_aim`):
    /// the stand-in prints the cards, and the wait lets its process write them
    /// and the host's reader queue them — nothing is drawn meanwhile.
    fn afterAim(self: *Gate) !void {
        if (self.cards_after_aim == 0) return;
        const count = self.cards_after_aim;
        self.cards_after_aim = 0;
        try self.model.interject(count);
        std.Io.sleep(io, .fromMilliseconds(500), .awake) catch {};
    }

    fn typeText(self: *Gate, text: []const u8) !void {
        try self.harness.open();
        try self.harness.typeText(text);
        self.draw();
        try self.harness.close();
        try self.settle(2);
    }

    fn pressKey(self: *Gate, code: dvui.enums.Key) !void {
        try self.pressKeyMod(code, .none);
    }

    fn pressKeyMod(self: *Gate, code: dvui.enums.Key, mod: dvui.enums.Mod) !void {
        try self.harness.open();
        try self.harness.pressKeyMod(code, mod);
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    /// Type `text` into the composer and press Enter — how a person sends.
    fn send(self: *Gate, text: []const u8) !void {
        try self.clickTag(chat_pane.composer_tag);
        try self.typeText(text);
        try self.pressKey(.enter);
    }

    /// A `/` command from the keyboard alone: `Ctrl+K` puts the keyboard in
    /// the composer with `/` typed, then the name, then Enter.
    fn command(self: *Gate, name: []const u8) !void {
        try self.pressKeyMod(.k, @import("shortcuts.zig").primary_mod);
        try self.typeText(name);
        try self.pressKey(.enter);
        try self.settle(3);
    }

    /// Draw frames until `ready` says so, answering every approval card that
    /// appears on the way with a real click on "Allow once".
    fn waitFor(self: *Gate, what: []const u8, comptime ready: fn (*Gate) bool) !void {
        const start = nowMs();
        var reported = start;
        while (!ready(self)) {
            if (self.pendingApproval()) {
                try self.clickText("Allow once");
                self.approval_clicks += 1;
                continue;
            }
            // A turn that failed on the model's thread brings nothing more:
            // say so now rather than wait for the hang stop. (`failure` is
            // written before `finished` turns true.)
            if (self.model.finished()) if (self.model.failure) |err| {
                std.debug.print("gate 16 @{d}: the model's turn failed ({s}) while waiting for {s}\n", .{ self.harness.scale, @errorName(err), what });
                return err;
            };
            if (nowMs() - reported >= wait_report_ms) {
                reported = nowMs();
                std.debug.print("gate 16 @{d}: still waiting for {s}, {d} s on\n", .{ self.harness.scale, what, @divTrunc(reported - start, 1000) });
            }
            try self.frame();
            std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
        }
    }

    fn pendingApproval(self: *Gate) bool {
        for (self.scene.chat.convo.entries.items) |item| switch (item) {
            .approval => |approval| if (approval.choice == .none) return true,
            else => {},
        };
        return false;
    }

    /// The person sent a message: the model plays `turn` on the other side.
    fn startTurn(self: *Gate, script: *const stand_in.Turn) !void {
        if (!self.scene.chat.busy) {
            std.debug.print("gate 16 @{d}: the message did not start a turn\n", .{self.harness.scale});
            return error.TurnNotSent;
        }
        try self.model.start(script);
    }

    /// Until the turn's `result` has been folded into the chat and its
    /// checkpoint row is up.
    fn finishTurn(self: *Gate, turns_before: u32) !void {
        const Wait = struct {
            var wanted: u32 = 0;
            fn ended(gate: *Gate) bool {
                return gate.model.finished() and !gate.scene.chat.busy and gate.scene.chat.turn >= wanted;
            }
        };
        Wait.wanted = turns_before + 1;
        try self.waitFor("the turn's result", Wait.ended);
        try self.model.join();
        try self.settle(3);
        if (self.model.tool_errors > 0) {
            std.debug.print("gate 16: the engine refused a tool: {s}\n", .{std.mem.sliceTo(&self.model.last_tool_error, 0)});
            return error.ToolRefused;
        }
    }

    /// A whole turn: sent from the composer, played, ended.
    fn playTurn(self: *Gate, text: []const u8, script: *const stand_in.Turn) !void {
        const before = self.scene.chat.turn;
        try self.send(text);
        try self.startTurn(script);
        try self.finishTurn(before);
    }

    fn expectLintClean(self: *Gate, label: []const u8) !void {
        // The agent is held off the panes meanwhile, as for a click: a layout
        // is measured at rest. Two frames after a card made the transcript
        // longer than its pane its scroll bar has its first frame, a pixel
        // narrower than the bar asks: a finding nobody could ever see.
        self.holding = true;
        defer self.holding = false;
        // The pointer off every control first: a tooltip left up under the
        // last click is the design system's transient, not this layout.
        try self.harness.open();
        try self.harness.moveTo(2, 2);
        self.draw();
        try self.harness.close();
        try self.settle(3);
        try self.afterAim();
        try self.settle(2);
        var lint = try self.harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        var counted: usize = 0;
        for (lint.findings.items) |finding| {
            if (self.scene.chat.sheet != null and knownSheetColumn(finding)) continue;
            std.debug.print("gate 16 ({s}) @{d}: {s}:{d} {s}: {s} ({s} in {s})\n", .{ label, self.harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message, finding.widget, finding.parent });
            counted += 1;
        }
        try expectEqual(@as(usize, 0), counted);
    }

    /// The `/history` sheet's `column` findings, which predate this gate and
    /// are held out the same way `checkpoint_summary_tests.zig` holds them out:
    /// to that rule the sheet's header, its tabs and each row's top line and
    /// action row are "rows" of one container whose second children (a title,
    /// a tab, a thumbnail's caption, a spacer) were never meant to line up.
    /// Every OTHER rule still holds the sheet.
    fn knownSheetColumn(finding: ui_lint.Finding) bool {
        if (finding.rule != .column) return false;
        return chat_pane.ownsSourceFile(finding.src_file) or std.mem.endsWith(u8, finding.src_file, "tabs.zig");
    }

    // ─── What the test reads ────────────────────────────────────────────────

    fn ball(self: *Gate) ?api.Entity {
        return self.session.findEntityByName("Ball");
    }

    fn ballY(self: *Gate) f32 {
        const entity = self.ball() orelse return std.math.nan(f32);
        return self.session.world.getComponent(entity, components.Transform).?.position[1];
    }

    fn ballMaterial(self: *Gate) []const u8 {
        const entity = self.ball() orelse return "";
        const renderer = self.session.world.getComponent(entity, components.MeshRenderer) orelse return "";
        return renderer.getMaterial();
    }

    fn ballHasScript(self: *Gate) bool {
        const entity = self.ball() orelse return false;
        return self.session.world.getComponent(entity, components.ScriptComponent) != null;
    }

    const Colours = struct { red: usize, blue: usize };

    /// **The picture, in numbers**: the game camera's frame rendered through
    /// the editor's renderer, and how many of its pixels are plainly red and
    /// plainly blue (the clear colour and the grey ground are neither).
    fn probe(self: *Gate) !Colours {
        const path = ".zigame/screenshots/gate16-probe.png";
        try self.session.ops().screenshot(.{ .path = path, .width = probe_width, .height = probe_height, .camera = .game });
        const bytes = try self.session.project.readFile(allocator, path, 16 << 20);
        defer allocator.free(bytes);
        var image = try png.decode(allocator, bytes);
        defer image.deinit(allocator);
        var colours: Colours = .{ .red = 0, .blue = 0 };
        var at: usize = 0;
        while (at + 3 < image.rgba.len) : (at += 4) {
            const red: u32 = image.rgba[at];
            const green: u32 = image.rgba[at + 1];
            const blue: u32 = image.rgba[at + 2];
            if (red > 100 and red > 2 * green and red > 2 * blue) colours.red += 1;
            if (blue > 100 and blue > 2 * red and 2 * blue > 3 * green) colours.blue += 1;
        }
        return colours;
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

    fn entry(self: *Gate, index: usize) *conversation.Entry {
        return &self.scene.chat.convo.entries.items[index];
    }

    /// The tag the next-step chip for `action` is drawn with.
    fn chipTag(self: *Gate, action: turn_summary.Action) ?[]const u8 {
        for (self.scene.chat.suggestions.slice(), 0..) |chip, index| {
            if (chip == action) return ChatPane.suggestion_tags[index];
        }
        return null;
    }

    /// `git` in the project (through `git_process`, never an ancestor's
    /// repository), trimmed (the caller frees).
    fn git(self: *Gate, argv: []const []const u8) ![]u8 {
        var full: std.ArrayList([]const u8) = .empty;
        defer full.deinit(allocator);
        try full.append(allocator, "git");
        try full.appendSlice(allocator, argv);
        const result = try git_process.run(allocator, io, self.root, full.items);
        defer allocator.free(result.stderr);
        errdefer allocator.free(result.stdout);
        if (!result.term.success()) return error.GitFailed;
        const trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
        const copy = try allocator.dupe(u8, trimmed);
        allocator.free(result.stdout);
        return copy;
    }

    /// The commit whose subject is `subject` (the caller frees).
    fn commitNamed(self: *Gate, subject: []const u8) ![]u8 {
        const pattern = try std.fmt.allocPrint(allocator, "--grep=^{s}$", .{subject});
        defer allocator.free(pattern);
        return self.git(&.{ "log", "--all", "--format=%H", "-n", "1", pattern });
    }

    fn exists(self: *Gate, relative: []const u8) bool {
        return self.session.project.exists(relative);
    }

    /// A file the stand-in CLI wrote in its folder — `u<turn>.json` is the
    /// user line that reached it (the caller frees).
    fn readCliFile(self: *Gate, name: []const u8) ![]u8 {
        var dir = try Dir.cwd().openDir(io, self.cli_dir, .{});
        defer dir.close(io);
        return dir.readFileAlloc(io, name, allocator, .limited(1 << 20));
    }

    /// The scene file at a commit, parsed into `arena`.
    fn sceneAt(self: *Gate, arena: std.mem.Allocator, commit: []const u8) !std.json.Value {
        const spec = try std.fmt.allocPrint(allocator, "{s}:scenes/main.json", .{commit});
        defer allocator.free(spec);
        const text = try self.git(&.{ "show", spec });
        defer allocator.free(text);
        return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{ .allocate = .alloc_always });
    }
};

fn hasGit() bool {
    const result = std.process.run(allocator, io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

fn nowMs() i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn agentReady(gate: *Gate) bool {
    return gate.agent.status == .ready;
}

fn modelHeld(gate: *Gate) bool {
    return gate.model.isHeld();
}

/// The entity called `name` in a parsed scene file, or null.
fn sceneEntity(scene: std.json.Value, name: []const u8) ?std.json.ObjectMap {
    const entities = scene.object.get("entities") orelse return null;
    for (entities.array.items) |value| {
        const entity_name = value.object.get("name") orelse continue;
        if (entity_name == .string and std.mem.eql(u8, entity_name.string, name)) return value.object;
    }
    return null;
}

fn open(scale: f32) !struct { harness: *Harness, gate: *Gate } {
    const harness = try allocator.create(Harness);
    errdefer allocator.destroy(harness);
    harness.* = try harness_mod.openShared(allocator, window_width, window_height);
    errdefer harness.deinit();
    harness.scale = scale;
    const gate = try Gate.init(harness);
    errdefer gate.deinit();
    try gate.settle(10);
    try gate.waitFor("the CLI's init", agentReady);
    return .{ .harness = harness, .gate = gate };
}

fn close(opened: anytype) void {
    opened.gate.deinit();
    opened.harness.deinit();
    allocator.destroy(opened.harness);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("expected to find \"{s}\" in:\n{s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

// ─── The gate ───────────────────────────────────────────────────────────────

test "gate 16: a red ball bounces within two approval clicks, turns blue while it plays, and /history rolls back, keeps the script aside, forks, names, switches both ways and compares" {
    // The 175 % first: a failure there is the one a live drive meets.
    for ([_]f32{ 1.75, 1 }) |scale| try runGate(scale);
}

/// The whole gate, once, at `scale`.
fn runGate(scale: f32) !void {
    const opened = try open(scale);
    defer close(opened);
    const gate = opened.gate;
    const chat = &gate.scene.chat;
    const flow_started = nowMs();

    // ── The first launch: the tour, walked with the keyboard ────────────────
    // (the shell starts it once per person; one tooltip a step, Enter through them)
    gate.scene.tour.start();
    try gate.settle(ui_dump.Run.settle_frames);
    try expect(gate.scene.tour.isOpen());
    for (0..gate.scene.tour.count()) |_| try gate.pressKey(.enter);
    try expect(!gate.scene.tour.isOpen());
    try expect(gate.scene.tour_done);

    // ── Turn 1: "Make a red ball bounce on the ground" ─────────────────────
    // The empty chat offers the template's three prompts; the first is the
    // gate's sentence. A click fills the composer and sends nothing.
    try expectEqualStrings("Make a red ball bounce on the ground", chat.example_prompts.get(0));
    try gate.clickTag(prompt_chips.chip_tags[0]);
    try expectEqualStrings("Make a red ball bounce on the ground", std.mem.sliceTo(&chat.composer_buffer, 0));
    try expect(!chat.busy);
    const first_turn_started = nowMs();
    try gate.clickTag(chat_pane.composer_tag);
    try gate.pressKey(.enter);
    try gate.startTurn(&turn_red_ball);
    try gate.finishTurn(0);
    const first_turn_ms = nowMs() - first_turn_started;

    // No approval card: saving the scene is a project edit; it was the
    // one card until 2026-12-05.
    try expectEqual(@as(usize, 0), gate.model.approvals_asked);
    try expectEqual(@as(usize, 0), gate.model.approvals_allowed);
    try expectEqual(gate.model.approvals_asked, gate.approval_clicks);
    try expect(gate.approval_clicks <= max_approval_clicks);
    if (bench.clockVerdict().trusted) try expect(first_turn_ms < max_first_turn_ms);
    // The world has what the agent made.
    try expect(gate.session.findEntityByName("Ground") != null);
    try expectEqualStrings("red", gate.ballMaterial());
    // The turn's checkpoint row: what changed, in words, and what it cost.
    const first_row = gate.newest(.checkpoint) orelse return error.NoCheckpointRow;
    try expectEqual(@as(u32, 1), gate.entry(first_row).checkpoint.turn);
    try expectContains(gate.entry(first_row).checkpoint.changes.headline, "Ball");
    try expectContains(gate.entry(first_row).checkpoint.changes.headline, "Ground");
    try expectEqualStrings("$0.21 · 48 s · 10 tools", gate.entry(first_row + 1).system.text);
    try gate.expectLintClean("turn 1 ended");

    // ── Play it: the ball falls and bounces, red in the picture ─────────────
    try gate.clickTag(gate.chipTag(.play) orelse return error.NoPlayChip);
    try expectEqual(api.PlayState.playing, gate.session.play_state);
    try expect(!chat.busy);
    var lowest: f32 = gate.ballY();
    var rebound: f32 = 0;
    for (0..bounce_frames) |_| {
        try gate.frame();
        const height = gate.ballY();
        if (height < lowest) {
            lowest = height;
            rebound = 0;
        } else rebound = @max(rebound, height - lowest);
    }
    if (!(lowest < 0.7 and rebound > 0.5)) {
        std.debug.print("gate 16: the ball's lowest point {d:.3}, then up by {d:.3}\n", .{ lowest, rebound });
        return error.BallDidNotBounce;
    }
    const red_playing = try gate.probe();
    if (!(red_playing.red > ball_pixels and red_playing.blue == 0)) {
        std.debug.print("gate 16: while playing, red {d} px, blue {d} px\n", .{ red_playing.red, red_playing.blue });
        return error.BallNotRed;
    }

    // ── Turn 2: "make it blue", while it plays ─────────────────────────────
    const turns_before_blue = chat.turn;
    // What came with an update, still up: the next message takes it away.
    chat.news_card = .up;
    try gate.send("make it blue");
    try gate.startTurn(&turn_blue);
    try gate.waitFor("the colour change", modelHeld);
    // The reply is still being written, the game still runs, and the ball in
    // the picture is blue.
    try expect(chat.busy);
    try expectEqual(.none, chat.news_card);
    try expectEqual(api.PlayState.playing, gate.session.play_state);
    try gate.settle(2);
    const blue_playing = try gate.probe();
    if (!(blue_playing.blue > ball_pixels and blue_playing.red == 0)) {
        std.debug.print("gate 16: mid-turn, red {d} px, blue {d} px\n", .{ blue_playing.red, blue_playing.blue });
        return error.BallNotBlue;
    }
    gate.model.release();
    try gate.finishTurn(turns_before_blue);
    try expectEqual(api.PlayState.playing, gate.session.play_state);
    // The turn's checkpoint is the COLOUR, not the frame the game was on.
    const blue_commit = try gate.commitNamed("agent: Made the ball blue");
    defer allocator.free(blue_commit);
    {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const scene = try gate.sceneAt(arena_state.allocator(), blue_commit);
        const saved_ball = sceneEntity(scene, "Ball") orelse return error.NoBallInScene;
        const saved = saved_ball.get("components").?.object;
        try expectEqualStrings("blue", saved.get("MeshRenderer").?.object.get("material").?.string);
        const position = saved.get("Transform").?.object.get("position").?.array.items;
        const saved_y: f64 = switch (position[1]) {
            .float => |value| value,
            .integer => |value| @floatFromInt(value),
            else => return error.BadPosition,
        };
        if (@abs(saved_y - ball_start_y) > 1e-4) {
            std.debug.print("gate 16: the blue checkpoint saved the ball at y = {d} (it starts at {d})\n", .{ saved_y, ball_start_y });
            return error.CheckpointSavedTheFrame;
        }
    }
    const blue_row = gate.newest(.checkpoint) orelse return error.NoCheckpointRow;
    try expectEqual(@as(u32, 2), gate.entry(blue_row).checkpoint.turn);
    try expectContains(gate.entry(blue_row).checkpoint.changes.headline, "MeshRenderer");
    try expect(std.mem.indexOf(u8, gate.entry(blue_row).checkpoint.changes.headline, "Transform") == null);

    // Stop: the ball is back where it started — and still blue.
    try gate.clickTag(preview_pane.Tool.stop.tagName().?);
    try expectEqual(api.PlayState.stopped, gate.session.play_state);
    try expectEqualStrings("blue", gate.ballMaterial());
    try std.testing.expectApproxEqAbs(ball_start_y, gate.ballY(), 1e-4);
    const blue_stopped = try gate.probe();
    try expect(blue_stopped.blue > ball_pixels and blue_stopped.red == 0);

    // ── Turns 3 and 4: the script, then the crate ──────────────────────────
    try gate.playTurn("make it bounce forever", &turn_script);
    try expect(gate.exists("scripts/bounce.lua"));
    try expect(gate.ballHasScript());
    try gate.playTurn("add a green crate for it to land on", &turn_crate);
    try expect(gate.session.findEntityByName("Crate") != null);
    const crate_commit = try gate.commitNamed("agent: Added a green crate");
    defer allocator.free(crate_commit);

    // ── /history: roll back to turn two ────────────────────────────────────
    const main_line = try gate.git(&.{ "branch", "--show-current" });
    defer allocator.free(main_line);
    try gate.command("history");
    try expect(chat.sheet != null);
    try gate.clickTag(ChatPane.history_filter_tag);
    try gate.typeText("blue");
    try gate.expectLintClean("/history filtered to turn two");
    try gate.clickText("Roll back");
    const confirm_index = gate.newest(.history_confirm) orelse return error.NoConfirmCard;
    {
        const card = &gate.entry(confirm_index).history_confirm;
        try expectEqualStrings(blue_commit, card.target);
        // The deletion is NAMED, and it is exactly the script.
        try expectEqual(@as(usize, 1), card.deleted.len);
        try expectEqualStrings("scripts/bounce.lua", card.deleted[0]);
        try expect(!card.ready());
    }
    try gate.expectLintClean("the rollback card");
    // Pressing Roll back before choosing does nothing.
    try gate.clickText("Roll back");
    try expect(gate.exists("scripts/bounce.lua"));
    try gate.clickText("Keep them aside");
    try expect(gate.entry(confirm_index).history_confirm.ready());
    try gate.clickText("Roll back");
    try expect(!gate.exists("scripts/bounce.lua"));
    {
        const sets = try gate.session.ops().listAside(allocator);
        defer sets.deinit();
        try expectEqual(@as(usize, 1), sets.items.len);
        try expectEqual(@as(usize, 1), sets.items[0].files.len);
        try expectEqualStrings("scripts/bounce.lua", sets.items[0].files[0].path);
        const kept = try std.fmt.allocPrint(allocator, ".zigame/aside/{s}/files/scripts/bounce.lua", .{sets.items[0].id});
        defer allocator.free(kept);
        try expect(gate.exists(kept));
    }
    // The world followed the files: turn two's blue ball, no script, no crate.
    try expect(gate.session.findEntityByName("Crate") == null);
    try expectEqualStrings("blue", gate.ballMaterial());
    try expect(!gate.ballHasScript());
    try std.testing.expectApproxEqAbs(ball_start_y, gate.ballY(), 1e-4);

    // ── Fork from turn four, and name it ───────────────────────────────────
    try gate.command("history");
    try gate.clickTag(ChatPane.history_filter_tag);
    try gate.typeText("crate");
    try gate.clickTag("history_row_fork");
    {
        const sheet = &(chat.sheet orelse return error.SheetClosed);
        if (sheet.naming == null) {
            std.debug.print("gate 16: Fork from here opened no field to name the fork\n", .{});
            return error.ForkHasNoName;
        }
        try gate.settle(2);
        try expect(sheet.name_focused);
    }
    try gate.expectLintClean("naming the fork");
    try gate.typeText("crate branch");
    try gate.pressKey(.enter);
    {
        const forks = try gate.session.ops().listForks(allocator);
        defer forks.deinit();
        try expectEqual(@as(usize, 1), forks.items.len);
        try expectEqualStrings("crate branch", forks.items[0].name);
        try expectEqualStrings("crate-branch", forks.items[0].slug);
        try expectEqualStrings(crate_commit, forks.items[0].tip);
    }

    // ── Switch to the fork, and back ───────────────────────────────────────
    try gate.clickText("Forks");
    try gate.expectLintClean("the Forks tab on the main line");
    try gate.clickText("Switch");
    const to_fork = gate.newest(.history_confirm) orelse return error.NoConfirmCard;
    {
        // Nothing is deleted going TO the fork: the script comes back.
        const card = &gate.entry(to_fork).history_confirm;
        try expect(card.ready());
        try expectEqual(@as(usize, 0), card.deleted.len);
        var comes_back = false;
        for (card.restored) |path| {
            if (std.mem.eql(u8, path, "scripts/bounce.lua")) comes_back = true;
        }
        try expect(comes_back);
    }
    try gate.clickText("Switch");
    // The card becomes what happened.
    try expectContains(gate.entry(to_fork).system.text, "Switched to fork/crate-branch");
    try expect(gate.session.findEntityByName("Crate") != null);
    try expect(gate.exists("scripts/bounce.lua"));
    try expect(gate.ballHasScript());
    {
        const branch = try gate.git(&.{ "branch", "--show-current" });
        defer allocator.free(branch);
        try expectEqualStrings("fork/crate-branch", branch);
    }

    try gate.command("history");
    try gate.clickText("Forks");
    try gate.expectLintClean("the Forks tab on the fork");
    try gate.clickText("Switch");
    const to_main = gate.newest(.history_confirm) orelse return error.NoConfirmCard;
    {
        const card = &gate.entry(to_main).history_confirm;
        try expectEqual(@as(usize, 1), card.deleted.len);
        try expectEqualStrings("scripts/bounce.lua", card.deleted[0]);
    }
    try gate.clickText("Delete 1 file");
    try gate.clickText("Switch");
    try expectContains(gate.entry(to_main).system.text, "Switched to ");
    try expect(gate.session.findEntityByName("Crate") == null);
    try expect(!gate.exists("scripts/bounce.lua"));
    try expectEqualStrings("blue", gate.ballMaterial());
    {
        const branch = try gate.git(&.{ "branch", "--show-current" });
        defer allocator.free(branch);
        try expectEqualStrings(main_line, branch);
    }

    // ── Compare the two ────────────────────────────────────────────────────
    try gate.command("history");
    try gate.clickText("Forks");
    try gate.clickText("Compare");
    const compare_index = gate.newest(.comparison) orelse return error.NoComparisonCard;
    {
        const card = &gate.entry(compare_index).comparison;
        try expect(!card.identical);
        // From the fork to where the tree is: the main line has no script and
        // no crate.
        var saw_script = false;
        for (card.files) |file| {
            if (std.mem.eql(u8, file.path, "scripts/bounce.lua")) {
                saw_script = true;
                try expectEqual(api.FileDiff.Change.removed, file.change);
            }
        }
        try expect(saw_script);
        var saw_crate = false;
        for (card.scenes) |scene| {
            for (scene.removed) |line| {
                if (std.mem.indexOf(u8, line, "Crate") != null) saw_crate = true;
            }
        }
        try expect(saw_crate);
    }
    try gate.expectLintClean("the comparison card");

    const flow_ms = nowMs() - flow_started;
    if (bench.clockVerdict().trusted) try expect(flow_ms < max_first_turn_ms);
    std.debug.print("gate 16 @{d}: turn 1 in {d} ms with {d} approval click(s); the whole flow in {d} ms\n", .{ gate.harness.scale, first_turn_ms, gate.approval_clicks, flow_ms });
}

/// One cycle of the gate's editor on the shared device: opened, a turn played
/// through the stand-in, the game played and pictured, and closed again.
/// Drawn at rest after the turn and while the game plays: a frame that draws
/// the same things again makes nothing new on the device.
fn deviceCycle() !void {
    const opened = try open(1.75);
    defer close(opened);
    const gate = opened.gate;
    try gate.clickTag(prompt_chips.chip_tags[0]);
    try gate.clickTag(chat_pane.composer_tag);
    try gate.pressKey(.enter);
    try gate.startTurn(&turn_red_ball);
    try gate.finishTurn(0);
    opened.harness.drawn = true;
    try gate.settle(4);
    opened.harness.drawn = false;
    try gate.clickTag(gate.chipTag(.play) orelse return error.NoPlayChip);
    try gate.settle(26);
    opened.harness.drawn = true;
    try gate.settle(4);
    _ = try gate.probe();
    try gate.clickTag(preview_pane.Tool.stop.tagName().?);
    try expect(opened.harness.picture == .whole);
}

test "the gate's editor gives the shared device back" {
    // Everything the gate opens on the one device the whole binary shares —
    // two panes, the preview's renderer behind the agent's screenshots and the
    // probe, the chat's thumbnails — is paid for by a later, innocent test if
    // it stays (docs/TESTING.md). One cycle warms
    // the caches, then three more must leave the census flat.
    if (!hasGit()) return error.SkipZigTest;
    const device = try @import("../gpu/headless.zig").sharedDevice();
    try deviceCycle();
    const guard = @import("../gpu/headless.zig").CensusGuard.take(device.instance);
    for (0..3) |_| try deviceCycle();
    try guard.expectFlat("three gate 16 editor cycles");
}

// ─── The journey: the person directs the build ──────────────────────────────

/// What the model asks before it builds:
/// how long and how it looks, the option it recommends
/// first. One line: the stand-in prints it inside a JSONL line.
const journey_questions = "{\"questions\":[" ++
    "{\"question\":\"How long should the game be?\",\"header\":\"Scope\",\"options\":[{\"label\":\"Three short levels\",\"description\":\"About five minutes, with a level select\",\"recommended\":true},{\"label\":\"One level\",\"description\":\"A single two-minute run\"}]}," ++
    "{\"question\":\"Which look?\",\"header\":\"Art style\",\"options\":[{\"label\":\"Low-poly\",\"description\":\"Flat colours, clean shapes\",\"recommended\":true},{\"label\":\"Toon, with outlines\",\"description\":\"Cel shading and inked edges\"},{\"label\":\"Pixel art\",\"description\":\"Crisp low-resolution sprites\"}]}]}";
/// The Look pass's question (fox run 5, 2026-10-18): the hero and one piece
/// of the world are shown, and nothing is laid out before a yes.
const look_question_text = "Is this the look?";
const look_question = "{\"questions\":[{\"question\":\"" ++ look_question_text ++ "\",\"header\":\"Look\",\"options\":[{\"label\":\"Yes, lay out the level\",\"description\":\"Build on these pieces\",\"recommended\":true},{\"label\":\"Change it\",\"description\":\"Say what to change\"}]}]}";
/// The hero and the one piece of the world the Look pass makes and shows.
const hero_json =
    \\{"name":"Hero","components":{"Transform":{"position":[0,1,0]},"MeshRenderer":{"mesh":"cube","material":"orange"}}}
;
const platform_json =
    \\{"name":"Platform","components":{"Transform":{"position":[0,0,0],"scale":[3,0.5,3]},"MeshRenderer":{"mesh":"cube","material":"green"}}}
;
/// The check-in that ends a pass: where the game is, and what next. The
/// greybox says what it is.
const check_in_question_text = "Pass 2 is done: the level is laid out (layout only — the art comes in pass 3). What next?";
const check_in_question = "{\"questions\":[{\"question\":\"" ++ check_in_question_text ++ "\",\"header\":\"Next pass\",\"options\":[{\"label\":\"Dress it next\",\"description\":\"Real models from the kit, props and depth\",\"recommended\":true},{\"label\":\"Change the layout first\",\"description\":\"Say what to move\"}]}]}";
const journey_plan = "# A one-level low-poly platformer\n" ++
    "1. DESIGN.md: your decisions under Decisions, the core loop, the art direction.\n" ++
    "2. The look: the hero and one platform in the chosen style, shown to you before anything else.\n" ++
    "3. Then, in this order: greybox the level, dress, light, score and tune it, checking in with you after each pass.";
const journey_design =
    \\# Hop
    \\
    \\## Decisions
    \\
    \\- Scope: one level, about two minutes (your choice).
    \\- Art style: low-poly (your choice).
    \\- Decided for you: a follow camera and the default keys; say if you want others.
    \\
    \\## Core loop
    \\
    \\Run, jump the gaps, reach the flag.
    \\
;

/// "Make me a small platformer", sent with Plan first on: the model reads the
/// scene, ASKS (the question card, in a turn where nothing may change yet),
/// puts its plan on the plan card, and only once the person approves writes
/// `DESIGN.md` with their decisions. Its first pass is the look — the hero
/// and one platform, checkpointed, looked at and put to the person as "Is
/// this the look?" — and only after that yes does it lay out the level,
/// checkpoint that pass, look at it and ask before the next one.
const turn_journey: stand_in.Turn = .{
    .actions = &.{
        .{ .tool = .{ .name = "list_entities" } },
        .{ .tool = .{ .name = "ask_person", .arguments = journey_questions, .keep_reply = true } },
        .{ .plan = journey_plan },
        .{ .write = .{ .path = "DESIGN.md", .content = journey_design } },
        .{ .tool = .{ .name = "spawn", .arguments = hero_json } },
        .{ .tool = .{ .name = "spawn", .arguments = platform_json } },
        .{ .tool = .{ .name = "checkpoint", .arguments = "{\"summary\":\"Pass 1: the look\"}" } },
        .{ .tool = .{ .name = "screenshot" } },
        .{ .tool = .{ .name = "ask_person", .arguments = look_question, .keep_reply = true } },
        .{ .tool = .{ .name = "spawn", .arguments = ground_json } },
        .{ .tool = .{ .name = "checkpoint", .arguments = "{\"summary\":\"Pass 2: the level laid out\"}" } },
        .{ .tool = .{ .name = "screenshot" } },
        .{ .tool = .{ .name = "ask_person", .arguments = check_in_question, .keep_reply = true } },
    },
    .reply = "Pass 2 is done: the level is laid out around the look you approved. Next I dress it, as you chose.",
    .total_cost_usd = 0.30,
    .duration_ms = 20_000,
};

fn questionPending(gate: *Gate) bool {
    for (gate.scene.chat.convo.entries.items) |item| switch (item) {
        .question => |question| if (!question.submitted) return true,
        else => {},
    };
    return false;
}

fn planCardPending(gate: *Gate) bool {
    for (gate.scene.chat.convo.entries.items) |item| switch (item) {
        .plan => |plan| if (plan.choice == .none) return true,
        else => {},
    };
    return false;
}

test "the journey: a plan turn asks before it builds, the first pass shows the look and lays nothing out before a yes, a real click answers each question card and reaches the model, and the pass ends with a check-in" {
    for ([_]f32{ 1.75, 1 }) |scale| try runJourney(scale);
}

/// The journey's first turn, once, at `scale`.
fn runJourney(scale: f32) !void {
    const opened = try open(scale);
    defer close(opened);
    const gate = opened.gate;
    const chat = &gate.scene.chat;

    // "Plan first" in the agent picker, then the person's one line.
    try gate.clickTag(chat_pane.model_pill_tag);
    try gate.clickTag(agent_picker.plan_first_tag);
    try expect(chat.plan_first);
    chat.toggleAgentPicker(null);
    const before = chat.turn;
    try gate.send("Make me a small platformer");
    try gate.startTurn(&turn_journey);

    // The model asks first — on the question card, while the plan turn may
    // change nothing (asking changes nothing; until 2026-10-17 the bridge
    // denied a plan turn's question).
    try gate.waitFor("the question card", questionPending);
    try expect(gate.agent.planPending());
    try gate.expectLintClean("the question card");
    try gate.clickText("One level");
    try gate.clickText("Low-poly" ++ ask_ops.recommended_suffix);
    try gate.clickText("Submit");

    // Then the plan, on the plan card; nothing is built before Approve.
    try gate.waitFor("the plan card", planCardPending);
    try expect(!gate.exists("DESIGN.md"));
    try expect(gate.session.findEntityByName("Ground") == null);
    try gate.clickText("Approve");

    // The first pass is the look: the hero and one platform, put to the
    // person before anything is laid out (fox run 5 showed a greybox first).
    try gate.waitFor("the look card", questionPending);
    try expect(gate.session.findEntityByName("Hero") != null);
    try expect(gate.session.findEntityByName("Platform") != null);
    try expect(gate.session.findEntityByName("Ground") == null);
    try gate.expectLintClean("the look card");
    try gate.clickText("Yes, lay out the level" ++ ask_ops.recommended_suffix);
    try gate.clickText("Submit");

    // The next pass ends with a check-in: another question, answered the same way.
    try gate.waitFor("the check-in after the pass", questionPending);
    try gate.clickText("Dress it next" ++ ask_ops.recommended_suffix);
    try gate.clickText("Submit");
    try gate.finishTurn(before);

    // What the model read back is the person's own choices.
    const kept = gate.model.keptReplies();
    try expectContains(kept, "1. [Scope] How long should the game be? -> One level\n");
    try expectContains(kept, "2. [Art style] Which look? -> Low-poly\n");
    try expectContains(kept, "1. [Look] " ++ look_question_text ++ " -> Yes, lay out the level\n");
    try expectContains(kept, "1. [Next pass] " ++ check_in_question_text ++ " -> Dress it next\n");
    // The look was answered before the check-in: the passes ran in order.
    const look_at = std.mem.indexOf(u8, kept, "[Look]") orelse return error.LookMissing;
    const next_at = std.mem.indexOf(u8, kept, "[Next pass]") orelse return error.CheckInMissing;
    try expect(look_at < next_at);
    // No approval card stood in front of a question; one plan, approved.
    try expectEqual(@as(usize, 0), gate.model.approvals_asked);
    try expectEqual(@as(usize, 0), gate.approval_clicks);
    try expectEqual(@as(usize, 1), gate.model.plans_approved);
    // The build came after the plan: the decisions in DESIGN.md, the look,
    // then the ground, each pass checkpointed.
    const design = try gate.session.project.readFile(allocator, "DESIGN.md", 1 << 16);
    defer allocator.free(design);
    try expectContains(design, "## Decisions");
    try expect(gate.session.findEntityByName("Ground") != null);
    const look_pass = try gate.commitNamed("agent: Pass 1: the look");
    defer allocator.free(look_pass);
    try expect(look_pass.len > 0);
    const layout_pass = try gate.commitNamed("agent: Pass 2: the level laid out");
    defer allocator.free(layout_pass);
    try expect(layout_pass.len > 0);
    std.debug.print("journey @{d}: three question cards (the look among them) and a plan card answered by clicks; the answers reached the model\n", .{scale});
}

/// The first hour's first sentence (2026-12-05).
const first_idea = "a top-down game where I'm a fox collecting mushrooms in a forest";

/// Whether Claude Code runs `name` with no approval card: it is on the
/// allowlist the editor gives every CLI (`agent/api.zig`).
fn onAllowlist(name: []const u8) bool {
    for (agent_mod.api.engine_tool_names) |allowed| {
        if (std.mem.eql(u8, allowed, name)) return true;
    }
    return false;
}

/// The first look's turn: the stand-in model makes exactly the calls the
/// first-look recipe prints (`project/agent_recipes.zig`), in its order, each
/// asking through `approve` first only where the allowlist would make the CLI
/// ask — so a recipe step that would raise a card raises one here too.
fn firstLookTurn(arena: std.mem.Allocator) !stand_in.Turn {
    const recipe = agent_recipes.find("first_look") orelse return error.FirstLookRecipeMissing;
    var actions: std.ArrayList(stand_in.Action) = .empty;
    for ([_][]const agent_recipes.Step{ recipe.example, recipe.verify }) |steps| {
        for (steps) |step| {
            const question = std.mem.eql(u8, step.tool, "ask_person");
            try actions.append(arena, .{ .tool = .{
                .name = step.tool,
                .arguments = if (step.args.len == 0) "{}" else step.args,
                .ask = !question and !onAllowlist(step.tool),
                .keep_reply = question,
            } });
        }
    }
    return .{
        .actions = actions.items,
        .reply = "A first look: you are the orange fox; arrows or WASD to move, take the red mushrooms. Everything is a stand-in shape for now.",
        .total_cost_usd = 0.40,
        .duration_ms = 150_000,
    };
}

fn questionCards(gate: *Gate) usize {
    var count: usize = 0;
    for (gate.scene.chat.convo.entries.items) |item| switch (item) {
        .question => count += 1,
        else => {},
    };
    return count;
}

test "the first look: a first idea becomes a played, checked and checkpointed game with no approval card and no question first, then ONE card whose clicked answer reaches the model" {
    // The first hour's
    // first turn asked two cards of questions, planned for 15 minutes, raised
    // about 40 approval cards and showed its first look after 25 min 55 s.
    for ([_]f32{ 1.75, 1 }) |scale| try runFirstLook(scale);
}

fn runFirstLook(scale: f32) !void {
    // The turn outlives the gate: closing it joins the model's thread, which
    // may still be playing the turn when a check fails.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const turn = try firstLookTurn(arena_state.allocator());
    const opened = try open(scale);
    defer close(opened);
    const gate = opened.gate;
    const chat = &gate.scene.chat;

    const before = chat.turn;
    try gate.send(first_idea);
    try gate.startTurn(&turn);

    // The first card is the one question, and the game is there before it.
    try gate.waitFor("the first look's question", questionPending);
    try expectEqual(@as(usize, 1), questionCards(gate));
    try expectEqual(@as(usize, 0), gate.model.approvals_asked);
    try expectEqual(@as(usize, 0), gate.approval_clicks);
    try expectEqual(@as(usize, 0), gate.model.tool_errors);
    try expect(gate.session.findEntityByName("Fox") != null);
    try expect(gate.session.findEntityByName("Mushroom") != null);
    try expect(gate.exists("assets/sounds/pickup.wav"));
    try expect(gate.exists("assets/music/playful.wav"));
    if (hasGit()) {
        const kept = try gate.commitNamed("agent: First look: a fox collecting mushrooms");
        defer allocator.free(kept);
        try expect(kept.len > 0);
    }
    try gate.expectLintClean("the first look's question");

    // The person picks the full art pass by a real click; the model reads it back.
    try gate.clickText("Full art pass" ++ ask_ops.recommended_suffix);
    try gate.clickText("Submit");
    try gate.finishTurn(before);
    try expectContains(gate.model.keptReplies(), "1. [Next] What next? -> Full art pass\n");
    std.debug.print("first look @{d}: {d} calls, 0 approval cards, one question card answered by a click\n", .{ scale, turn.actions.len });
}

/// The journey's first question, alone: asked, answered, replied to.
const turn_question: stand_in.Turn = .{
    .actions = &.{
        .{ .tool = .{ .name = "ask_person", .arguments = journey_questions, .keep_reply = true } },
    },
    .reply = "One level, low-poly: noted.",
    .total_cost_usd = 0.05,
    .duration_ms = 4_000,
};

/// The option of question `question` on the newest question card that is
/// picked, when exactly one is.
fn pickedOption(gate: *Gate, question: usize) ?usize {
    const index = gate.newest(.question) orelse return null;
    const card = &gate.entry(index).question;
    var picked: ?usize = null;
    for (card.questions[question].options, 0..) |_, option| {
        if (!card.selections[question].chosen[option]) continue;
        if (picked != null) return null;
        picked = option;
    }
    return picked;
}

test "the journey's clicks: a question card pushed up the transcript between a click's aim and its press still takes the press on the option aimed at" {
    // The flake the journey had (5 of 50 runs before 2026-10-18, 0 of 50
    // after): tool cards folded into the chat between the aim and the
    // press moved the card under the pointer. Here they arrive there on
    // purpose, three of them, for every click on the card.
    for ([_]f32{ 1.75, 1 }) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;
        const before = gate.scene.chat.turn;
        try gate.send("Make me a small platformer");
        try gate.startTurn(&turn_question);
        try gate.waitFor("the question card", questionPending);

        gate.cards_after_aim = 3;
        try gate.clickText("One level");
        try expectEqual(@as(?usize, 1), pickedOption(gate, 0));
        gate.cards_after_aim = 3;
        try gate.clickText("Toon, with outlines");
        try expectEqual(@as(?usize, 1), pickedOption(gate, 1));
        gate.cards_after_aim = 3;
        try gate.clickText("Submit");
        try gate.finishTurn(before);
        const kept = gate.model.keptReplies();
        try expectContains(kept, "1. [Scope] How long should the game be? -> One level\n");
        try expectContains(kept, "2. [Art style] Which look? -> Toon, with outlines\n");
    }
}

test "the journey's layout checks: tool cards that arrive just before a layout is measured are not in it" {
    for ([_]f32{ 1.75, 1 }) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;
        const before = gate.scene.chat.turn;
        try gate.send("Make me a small platformer");
        try gate.startTurn(&turn_question);
        try gate.waitFor("the question card", questionPending);
        gate.cards_after_aim = 2;
        try gate.expectLintClean("two cards, two frames before the measure");
        try gate.clickText("One level");
        try gate.clickText("Toon, with outlines");
        try gate.clickText("Submit");
        try gate.finishTurn(before);
    }
}

/// The question, then the look the person picked, then one they did not.
const turn_chosen_style: stand_in.Turn = .{
    .actions = &.{
        .{ .tool = .{ .name = "ask_person", .arguments = journey_questions, .keep_reply = true } },
        .{ .tool = .{ .name = "set_art_style", .arguments = "{\"style\":\"toon\"}", .ask = true } },
        .{ .tool = .{ .name = "set_art_style", .arguments = "{\"style\":\"pixel\"}", .ask = true } },
    },
    .reply = "Toon, as you chose; then pixel art, which you allowed.",
    .total_cost_usd = 0.06,
    .duration_ms = 5_000,
};

/// How many of the chat's system lines contain `text`.
fn systemLines(gate: *Gate, text: []const u8) usize {
    var count: usize = 0;
    for (gate.scene.chat.convo.entries.items) |item| switch (item) {
        .system => |line| if (std.mem.indexOf(u8, line.text, text) != null) {
            count += 1;
        },
        else => {},
    };
    return count;
}

test "the journey's chosen look: set_art_style with the style picked on the question card runs with no card and the chat says so, and another style asks" {
    for ([_]f32{ 1.75, 1 }) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;
        const before = gate.scene.chat.turn;
        try gate.send("Make me a small platformer");
        try gate.startTurn(&turn_chosen_style);
        try gate.waitFor("the question card", questionPending);
        try gate.clickText("One level");
        try gate.clickText("Toon, with outlines");
        try gate.clickText("Submit");
        try gate.finishTurn(before);
        // Both styles went through the approve bridge; only pixel art's raised
        // a card (the turn's wait answers a card with Allow once).
        try expectEqual(@as(usize, 2), gate.model.approvals_asked);
        try expectEqual(@as(usize, 2), gate.model.approvals_allowed);
        try expectEqual(@as(usize, 1), gate.approval_clicks);
        try expectEqual(@as(usize, 1), systemLines(gate, "Applying the art style you chose: Toon"));
        try expectEqual(@as(usize, 1), systemLines(gate, "Applying the art style you chose"));
        // Both calls ran: the project keeps the last.
        try expectContains(gate.session.project.manifest_text, "\"pixel\"");
    }
}

/// The question — and the person still reading when the bridge's wait ends:
/// the model reads that, and is held writing its reply.
const turn_question_unanswered: stand_in.Turn = .{
    .actions = &.{
        .{ .tool = .{ .name = "ask_person", .arguments = journey_questions, .keep_reply = true } },
        .hold,
    },
    .reply = "You have not answered yet: I will wait for your message.",
    .total_cost_usd = 0.04,
    .duration_ms = 3_000,
};

/// The turn the late answers start.
const turn_after_late_answers: stand_in.Turn = .{
    .actions = &.{},
    .reply = "One level, toon with outlines: noted.",
    .total_cost_usd = 0.06,
    .duration_ms = 2_000,
};

fn questionExpired(gate: *Gate) bool {
    const index = gate.newest(.question) orelse return false;
    return gate.entry(index).question.expired;
}

test "a card never expires silently: when the bridge stops waiting the card says so and stays answerable, and its Submit is the person's next message, queued behind the running turn, then a turn of its own" {
    for ([_]f32{ 1.75, 1 }) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const gate = opened.gate;
        const chat = &gate.scene.chat;
        // The test seam: the ten minutes a card waits become a moment.
        gate.agent.answer_wait = .fromMilliseconds(300);
        const before = chat.turn;
        try gate.send("Make me a small platformer");
        try gate.startTurn(&turn_question_unanswered);
        try gate.waitFor("the question card", questionPending);

        // The wait ends: the model reads that the answers will come as the
        // person's next message (and is held writing its reply).
        try gate.waitFor("the model past its unanswered call", modelHeld);
        try expectContains(gate.model.keptReplies(), ask_ops.left_open_text);
        // The card says so in one line, and stays answerable (until
        // 2026-10-18 it looked answerable and its Submit went nowhere).
        try gate.waitFor("the card's line", questionExpired);
        _ = try gate.locate(.{ .text = ChatPane.expired_question_note });
        try gate.expectLintClean("the expired question card");
        try gate.clickText("One level");
        try gate.clickText("Toon, with outlines");
        try gate.clickText("Submit");

        // The turn is still running: the answers wait for it, and say so.
        try expect(chat.busy);
        try expectEqual(@as(usize, 1), systemLines(gate, ChatPane.late_answers_queued));
        // The turn ends, and the answers go out as the person's next
        // message: a turn of their own.
        gate.model.release();
        const Wait = struct {
            var wanted: u32 = 0;
            fn lateTurn(waiting: *Gate) bool {
                return waiting.model.finished() and waiting.scene.chat.turn >= wanted and waiting.scene.chat.busy;
            }
        };
        Wait.wanted = before + 1;
        try gate.waitFor("the late answers' turn", Wait.lateTurn);
        try gate.model.join();
        try gate.startTurn(&turn_after_late_answers);
        try gate.finishTurn(before + 1);

        // What reached the CLI is the answer, in the words the tool answers in.
        const sent = try gate.readCliFile("u1.json");
        defer allocator.free(sent);
        try expectContains(sent, ask_ops.answered_lead);
        try expectContains(sent, "1. [Scope] How long should the game be? -> One level");
        try expectContains(sent, "2. [Art style] Which look? -> Toon, with outlines");
        // The chat shows it as the person's own message.
        const said = gate.newest(.user) orelse return error.NoUserMessage;
        try expectContains(gate.entry(said).user.text, "-> One level");
        std.debug.print("late answers @{d}: the expired card said so, its Submit waited for the turn and then started one\n", .{scale});
    }
}
