//! The editor window: a client-side title bar above a
//! horizontal `dvui.paned` with the chat pane on the left and the preview on the
//! right. The split ratio is persisted by `settings`. The title bar names the open
//! project, the MCP port a terminal agent can connect to, and the hosted agent.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const wgpu = @import("wgpu");
const platform = @import("../platform/window_sdl3.zig");
const settings = @import("settings.zig");
const update_notice = @import("update_notice.zig");
const tip_line = @import("tip_line.zig");
const chat_pane = @import("chat_pane.zig");
const chat_model_picker = @import("chat_model_picker.zig");
const model_names = @import("../agent/model_names.zig");
const chat_turbo = @import("chat_turbo.zig");
const preview_pane = @import("preview_pane.zig");
const agent_session = @import("agent_session.zig");
const title_bar = @import("title_bar.zig");
const window_keys = @import("window_keys.zig");
const keyboard_focus = @import("keyboard_focus.zig");
const theme_dvui = @import("theme_dvui.zig");
const layout = @import("layout.zig");
const tour_mod = @import("tour.zig");
const closing_question = @import("closing_question.zig");
const Session = @import("../ops/ops.zig").Session;
pub const Context = @import("context.zig").Context;
/// The window's other state: what it shows before a project is open.
pub const welcome = @import("welcome.zig");

const ChatPane = chat_pane.ChatPane;
const PreviewPane = preview_pane.PreviewPane;
const AgentSession = agent_session.AgentSession;
const log = @import("../util/log.zig").scoped(.shell);

pub const Shell = struct {
    allocator: std.mem.Allocator,
    session: *Session,
    /// Port of the MCP server, or null when it failed to start.
    mcp_port: ?u16,
    /// The hosted agent, or null in demo mode (`--demo`).
    agent: ?*AgentSession,
    settings: settings.Store,
    chat: ChatPane,
    preview: PreviewPane,
    /// A close that could not save, and its dialog.
    closing: closing_question.Question = .{},
    /// The ratio the paned widget edits in place (a clamped copy of the setting).
    layout_ratio: f32,
    /// The preview's screenshot counter last handed to the chat pane.
    seen_screenshots: u32 = 0,
    /// **The tour** (`tour.zig`): one bubble at a time over both panes, started
    /// when this user's `editor.json` says it was never finished or closed, and
    /// by `/tour` or the F1 sheet's button.
    tour: tour_mod.Tour = .{},
    /// The tour was still to come when this window opened: one thing at a time, so
    /// this run asks nothing else.
    first_launch: bool = false,

    /// Logical pixels.
    pub const title_bar_height: f32 = title_bar.height;
    pub const chat_min_width: f32 = 320;
    pub const preview_min_width: f32 = 320;
    /// **No gap between the panes.** The split used to keep a 4-pixel handle
    /// between them, and the window's own black showed through it beside the
    /// tool bar and the status strip. The chat's right edge is the divider
    /// now: dvui still takes a drag within 2 pixels of it, and `drawDivider`
    /// lights it while the pointer is on it.
    pub const handle_size: f32 = 0;
    /// Smallest window that fits both panes at their minimum widths.
    pub const min_window_width: f32 = chat_min_width + preview_min_width + handle_size + 2;
    pub const min_window_height: f32 = 360;

    /// Load settings and build both panes over the session. With `agent` the
    /// chat pane renders the agent host's stream; without it, the scripted demo.
    /// Written straight to where the shell stays (`PreviewPane.initInPlace`
    /// says why).
    pub fn init(
        self: *Shell,
        allocator: std.mem.Allocator,
        device: wgpu.WGPUDevice,
        queue: wgpu.WGPUQueue,
        instance: wgpu.WGPUInstance,
        renderer: *dvui.render_backend,
        session: *Session,
        mcp_port: ?u16,
        agent: ?*AgentSession,
    ) !void {
        var store = settings.Store.load(allocator);
        errdefer store.deinit();
        // **The blur, from the person's own preference.** `ds.glass` asks
        // `theme_dvui.backdropCapture()` every frame and that answers "on"
        // unless somebody said otherwise; this is where "otherwise" is read.
        // The environment still wins, so
        // `ZIGAME_GLASS=0` pins the opaque arm whatever the file says.
        theme_dvui.applyPreference(store.current.reduced_transparency);
        self.* = .{
            .allocator = allocator,
            .session = session,
            .mcp_port = mcp_port,
            .agent = agent,
            .settings = store,
            .chat = if (agent) |live| ChatPane.initLive(allocator, session, live) else try ChatPane.initDemo(allocator, session),
            .preview = undefined,
            .layout_ratio = store.current.split_ratio,
        };
        // The editor asks the CLI's own sign-in status each time it starts
        // one (`ChatPane.checkSignInAtStart`); a test's pane over a stand-in
        // CLI does not.
        self.chat.check_sign_in_at_start = true;
        self.preview.initInPlace(allocator, device, queue, instance, renderer, session);
        // What a person has to know before their first edit: a newer zigame's
        // project, or a scene that did not open (docs/PROJECT_FORMAT.md →
        // "A file this zigame cannot read"); then an older version's project
        // open in this one.
        var note_buffer: [256]u8 = undefined;
        if (@import("../ops/scene_guard.zig").openingNote(session, &note_buffer) orelse
            @import("../ops/engine_versions_ops.zig").openingNote(session, &note_buffer)) |note| self.preview.setNotice(note);
        // Once per person, not per project (`ZIGAME_TOUR=0|1` overrides).
        tour_mod.open(&self.tour, store.current.tour_done, tour_mod.envValue(), agent == null);
        self.first_launch = self.tour.due;
    }

    /// Save settings and release the panes.
    pub fn deinit(self: *Shell) void {
        // The Session may answer the agent after the store is gone.
        self.session.engine_update_host.state = null;
        self.preview.deinit();
        self.chat.deinit();
        self.settings.deinit();
    }

    /// Fold the agent's queued events into the chat (after the session's `pump`).
    pub fn pumpAgent(self: *Shell) void {
        self.chat.pumpAgent();
    }

    /// Advance the streamed conversation (the session ticks the world itself),
    /// hand a fresh preview screenshot to the chat's context, and keep its
    /// selected-entity context, its direct-edit captions and its play-mode edit
    /// list in step with the preview. All four are pointer copies:
    /// the preview owns the state and refreshes it as it draws.
    pub fn update(self: *Shell, dt: f32) void {
        if (self.preview.screenshot_seq != self.seen_screenshots) {
            self.seen_screenshots = self.preview.screenshot_seq;
            if (self.preview.last_screenshot) |path| self.chat.noteScreenshot(path);
        }
        self.chat.selected_entity = self.preview.drawer.selectionLabel();
        // The same hand-over for what the human just did with the mouse: it
        // lives in the preview pane (which records it) and is read by the chat
        // pane (which sends it). A pointer copy, every frame. (The play-mode
        // edit list the Keep card settles is the Session's, reached through
        // `keep_play_changes`, so it needs no hand-over.)
        self.chat.direct_edits = &self.preview.direct_edits;
        // The shared selection, so clicking a failing case on a `/test` card
        // selects the entity its event tail names.
        // Same pointer copy, same reason.
        self.chat.selection = &self.preview.drawer.state.selection;
        // The log drawer's console runs the chat's `/` commands by the chat's
        // own function.
        self.preview.console.commands = self.chat.consoleCommands();
        if (self.preview.takeKeepOffer()) |count| self.chat.offerKeepChanges(count);
        handOverSheets(&self.chat, &self.preview);
        // The preview draws `/settings`, and the Appearance section writes the
        // editor's own file — which is the shell's, so it is handed over by
        // pointer each frame (the way the chat gets the direct-edit ring).
        self.preview.settings_store = &self.settings;
        // The chat hands the agent the person's compaction window from it each
        // frame: a change in Settings → Coding agents needs no restart.
        self.chat.settings_store = &self.settings;
        // **The version check** (`update_notice.zig`): a finished check kept
        // in the person's `editor.json`, the daily one started when it is on
        // and due (once a run, off the frame), and the state handed to the
        // chat (the question, the line) and the Session (`check_engine_update`).
        const update_state = &self.settings.current.update_check;
        _ = update_notice.shared.poll(update_state, self.session.io);
        _ = update_notice.shared.startDaily(update_state, self.session.io);
        self.chat.update_check = update_notice.forChat(update_state, self.first_launch);
        self.session.engine_update_host.state = update_state;
        // The offers over the chat box; none while the tour is up, or still to come.
        self.chat.tip_watch.state = if (self.tour.isOpen() or self.tour.due) null else &self.settings.current.tips;
        // A finished overlay-bar recording becomes a chat card; the path is the
        // preview's until it is taken, and the chat copies what it keeps.
        if (self.preview.takeRecordingOffer()) |recording| {
            defer self.allocator.free(recording.path);
            self.chat.offerRecording(recording.frames, recording.rows, recording.path);
        }
        // Their pictures and videos are the preview's; the chat's card shows them.
        self.chat.followRecordings(&self.preview.recordings);
        // The tour is the shell's, since it points at both panes: what they ask
        // it for, and the sheet its step is about.
        self.tour.follow(&self.chat, &self.preview);
        // The chat's subagent groups and the preview's lane views: a group's
        // state on its view's label, its View link, and the views' Ask about
        // this copy (`chat_subagents.joinViews`).
        if (self.preview.lane_views) |views| self.chat.joinLaneViews(views);
        closing_question.tellSaves(self);
        self.chat.update(dt);
    }

    /// The steps a frame of the window owes the game, before their picture.
    pub fn stepPreview(self: *Shell, seconds: f64) u32 {
        return self.preview.advanceFrame(seconds);
    }

    /// Render the preview into its texture (between the settle and the visible pass).
    pub fn renderPreview(self: *Shell, ctx: *Context) !void {
        try self.preview.drawFrame(ctx);
    }

    /// Draw the whole window, and over it the question a close may ask.
    pub fn draw(self: *Shell, ctx: *Context) void {
        const Window = struct {
            shell: *Shell,
            ctx: *Context,
            pub fn draw(window: @This()) void {
                window.shell.drawWindow(window.ctx);
            }
        };
        self.closing.over(Window{ .shell = self, .ctx = ctx });
    }

    /// Title bar, then chat | preview.
    ///
    /// The outermost widget is `title_bar.windowRoot`: on a borderless window
    /// `ds.windowFrame`, the double hairline (a near-black outer ring against
    /// the desktop, a white ~10 % inner ring that lifts the app off it) that a
    /// custom-chrome window needs to read as a machined edge rather than as a
    /// rectangle of paint; the inner ring dims when the OS takes focus away, so
    /// an unfocused window recedes. On macOS, where the OS draws the window's
    /// edge, a plain fill.
    fn drawWindow(self: *Shell, ctx: *Context) void {
        var root = title_bar.windowRoot(@src(), ctx.window.isFocused(), title_bar.edgeOf(ctx.window));
        defer root.deinit();
        // The chords that work from anywhere — `Ctrl+P`, `Ctrl+K`, ``Ctrl+` ``
        // — BEFORE any widget draws: a focused text entry marks every key it
        // is handed as handled (`window_keys.zig`).
        window_keys.claim(ctx, &self.chat, &self.preview, root.data());

        // Photo mode (F11; docs/RENDERING.md → "Capture"): the picture alone,
        // at the window's size — no title bar, no chat, no split. The window
        // chords above still run, so F11 brings the chrome back.
        if (self.preview.photo_mode) {
            title_bar.hideNativeButtons(ctx.window);
            self.preview.draw(ctx);
            return;
        }

        // …and the tour's Esc / Enter / arrows, while it is on screen.
        self.tour.claimKeys(ctx, self.preview.keepsKeys(ctx));
        self.drawTitleBar(ctx);

        const total_width = root.data().contentRect().w;
        // Clamped so both panes keep their minimum, then SNAPPED so the two
        // meet on a physical pixel: an unsnapped boundary here is inherited by
        // every edge of both panes (`layout.snapSplitRatio`). The setting keeps
        // the ratio a drag chose; this is only what the frame is drawn with.
        self.layout_ratio = layout.snapSplitRatio(
            clampRatio(self.settings.current.split_ratio, total_width),
            total_width,
            handle_size,
            dvui.windowNaturalScale(),
        );
        const before = self.layout_ratio;

        var panes = dvui.paned(@src(), .{
            .direction = .horizontal,
            .collapsed_size = 0,
            .split_ratio = &self.layout_ratio,
            .handle_size = handle_size,
        }, .{ .expand = .both, .background = false });
        // What the preview needs to know about the chat before it decides who
        // owns the keyboard: an empty composer does not hold it, unless the tour
        // has just said to type there.
        ctx.composer_empty = self.chat.composerIsEmpty() and !self.tour.caret_lent;
        // Each pane's share of the frame, for the frame loop's report line
        // (`frame_phases.zig`): run 2's 10 fps was the chat, and said nowhere.
        const before_chat = if (ctx.frame_phases != null) ctx.window.getTime() else 0;
        if (panes.showFirst()) self.chat.draw(ctx);
        const before_preview = if (ctx.frame_phases != null) ctx.window.getTime() else 0;
        if (panes.showSecond()) self.preview.draw(ctx);
        if (ctx.frame_phases) |phases| {
            phases.addPane(.chat, before_preview - before_chat);
            phases.addPane(.preview, ctx.window.getTime() - before_preview);
        }
        const dragging = dvui.captured(panes.data().id);
        // dvui's own grab zone: within 2 logical pixels of the split.
        const on_divider = panes.mouse_dist <= divider_grab;
        const panes_rect = panes.data().rectScale().r;
        panes.deinit();
        if (dragging or on_divider) drawDivider(panes_rect, self.layout_ratio);
        // Over both panes, after them: the targets' rects are this frame's.
        self.tour.draw(tour_mod.Anchors.read(panes_rect, self.preview.viewport_rect));
        _ = tour_mod.remember(&self.tour, &self.settings.current.tour_done);

        // Last of all: the keyboard's focus ring, on whatever stop it is on,
        // in whichever panel (`keyboard_focus.drawRing`).
        keyboard_focus.drawRing();

        if (self.layout_ratio != before) {
            self.settings.current.split_ratio = clampRatio(self.layout_ratio, total_width);
        }
        if (!dragging) self.settings.save();
    }

    /// **The sheets the chat asked for, opened over the picture.** `/assets`
    /// in the chat opens a sheet over the PICTURE, which is the preview's to
    /// draw — so the request crosses here, like everything else one pane asks
    /// the other for. Public so a test scene can make the same hand-over the
    /// shell makes between frames (`ui_dump.Scene.hand_over`).
    pub fn handOverSheets(chat: *ChatPane, preview: *PreviewPane) void {
        // …and the one request that goes the OTHER way: Settings → Art tools →
        // Blender opens the chat's Set up Blender card.
        if (preview.takeBlenderCardRequest()) chat.openBlenderCard();
        // …and Settings → Coding agents → "Sign in again…" its sign-in.
        if (preview.takeSignInRequest()) chat.signInAgain();
        // …and "Set up" beside an agent there the card for that one.
        if (preview.takeSetUpRequest()) |provider| chat.setUpAgent(provider);
        // …and "Try it" on the sheet "What zigame can do" a sentence for the
        // chat box, never sent.
        if (preview.takeWordsRequest()) |words| chat.offerWords(words);
        // …and that the game was built, which the chat may have an offer about.
        if (preview.takeBuilt()) tip_line.noteBuilt(chat);
        if (preview.features_sheet.open) {
            const agents = chat.agentsHere();
            preview.features_sheet.known.setAgent(agents.any, agents.claude_code);
        }
        // …and Settings → Permissions → Turbo mode's Turn on and Turn off:
        // Turbo mode is the chat's, so the page asks, the chat answers in
        // its own words, and the page shows them and the chat's state.
        const turbo_section = &preview.settings_sheet.permissions_page.turbo;
        if (turbo_section.takeRequest()) |request| turbo_section.answered(chat_turbo.answer(chat, request));
        turbo_section.now = chat_turbo.snapshot(chat);
        if (chat.takeAssetsRequest()) |request| preview.openAssets(request.filterText());
        if (chat.takeSheetRequest()) |request| switch (request.which) {
            .input => preview.openInput(request.filterText()),
            .settings => preview.openSettings(),
            .permissions => preview.openPermissions(),
            .accounts => preview.openSettingsAt(.agent),
            .theme => preview.openTheme(),
            .style => preview.openStyle(),
            .screens => preview.openScreens(),
            .scenes => preview.openScenes(),
            .publish => preview.openPublish(),
            .upgrade => preview.openUpgrade(),
            .camera => preview.openCamera(),
            .prefabs => preview.openPrefabs(),
            .sounds => preview.openSounds(),
            .graph => preview.openStateGraph(null),
            .features => preview.openFeatures(request.filterText()),
            .news => preview.openNews(),
        };
    }

    /// How near the split the pointer lights the divider, in logical pixels:
    /// the zone dvui's paned widget takes a drag in (`max(handle / 2, 2)`).
    const divider_grab: f32 = 2;

    /// **The divider, lit** while the pointer is on it or dragging it. The
    /// panes meet edge to edge, so this line is the one sign that the edge
    /// moves; the cursor turns to the resize arrows there too (dvui).
    fn drawDivider(panes: dvui.Rect.Physical, ratio: f32) void {
        const scale = dvui.windowNaturalScale();
        const thick = @max(2, @round(2 * scale));
        const line: dvui.Rect.Physical = .{
            .x = @round(panes.x + panes.w * ratio - thick / 2),
            .y = panes.y,
            .w = thick,
            .h = panes.h,
        };
        line.fill(.{}, .{ .color = .{ .color = ds.tokens.current.accent } });
    }

    /// Keep both panes at or above their minimum widths.
    pub fn clampRatio(ratio: f32, total_width: f32) f32 {
        if (total_width <= 0) return ratio;
        const min_first = chat_min_width / total_width;
        const max_first = 1.0 - (preview_min_width + handle_size) / total_width;
        if (min_first > max_first) return 0.5;
        return std.math.clamp(ratio, min_first, max_first);
    }

    /// The actual provider and model while the host runs, else "Agent: none".
    /// The model by its name ("Opus 5.6", `AgentSession.modelName`): the one
    /// the CLI reported, or — between a pick and the `init` that confirms it —
    /// the one picked, never the model a restart left behind.
    pub fn agentCaption(self: *const Shell, buffer: []u8) []const u8 {
        const agent = self.agent orelse return "Agent: none";
        var title_buffer: [256]u8 = undefined;
        const name = agent.accounts.titleOf(agent.provider, agent.capabilities().display_name, &title_buffer);
        // A folder opened without trusting says so where the agent is named.
        const trust_suffix: []const u8 = if (agent.trust == .untrusted) " · untrusted" else "";
        var name_buffer: [model_names.max_len]u8 = undefined;
        return switch (agent.status) {
            .starting, .ready => if (agent.modelName(&name_buffer)) |model|
                std.fmt.bufPrint(buffer, "Agent: {s} · {s}{s}", .{ name, model, trust_suffix }) catch agent.capabilities().display_name
            else
                std.fmt.bufPrint(buffer, "Agent: {s}{s}", .{ name, trust_suffix }) catch agent.capabilities().display_name,
            .no_cli, .stopped, .exited => "Agent: none",
        };
    }

    fn drawTitleBar(self: *Shell, ctx: *Context) void {
        // The window is borderless, so the bar below IS the title bar: it is
        // what the window is dragged from and it carries the caption buttons
        // the OS used to draw. Installing the hit test is idempotent and only
        // the size is refreshed after the first frame.
        title_bar.installChrome(ctx.window);
        var mcp_buffer: [24]u8 = undefined;
        var agent_buffer: [96]u8 = undefined;
        const mcp_text: []const u8 = if (self.mcp_port) |port|
            std.fmt.bufPrint(&mcp_buffer, "MCP :{d}", .{port}) catch "MCP"
        else
            "MCP off";
        const agent_text = self.agentCaption(&agent_buffer);
        const agent_off = std.mem.eql(u8, agent_text, "Agent: none");
        var agent_clicked = false;
        title_bar.draw(ctx, self.session.project.manifest().name, &.{
            .{ .text = mcp_text, .dim = self.mcp_port == null, .mono = true },
            .{
                .text = agent_text,
                .dim = agent_off,
                .icon = ds.Source.namedIcon("bot", ds.icons.bot),
                // A click opens the agent and model picker (`chat_model_picker`).
                .tag = chat_model_picker.caption_tag,
                .clicked = &agent_clicked,
            },
        });
        if (agent_clicked) self.chat.toggleAgentPicker(title_bar.pressable_caption);
        if (title_bar.takeSettingsPress()) self.preview.toggleSettings();
    }
};

test "clampRatio keeps both panes at their minimum width" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.38), Shell.clampRatio(0.38, 2000), 0.0001);
    // 800 wide: chat needs 0.4, preview leaves at most 1 - 320/800 = 0.6 (the
    // panes meet with no handle between them).
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), Shell.clampRatio(0.2, 800), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), Shell.clampRatio(0.9, 800), 0.0001);
    // Too narrow for both: split evenly.
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), Shell.clampRatio(0.38, 500), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.38), Shell.clampRatio(0.38, 0), 0.0001);
}

test {
    _ = @import("screen_preview_tests.zig");
    // The window's other state and the bar they share; keeps their tests in the suite.
    _ = @import("welcome.zig");
    _ = @import("title_bar.zig");
    _ = @import("numbered_tags.zig");
    // The Phase 7 gate as a scenario test (docs/TESTING.md). It drives BOTH panes the way this file lays them out, so it is
    // named here; a plain `@import` never pulls in a file's test block.
    _ = @import("gate7_tests.zig");
    // The Phase 9 gate's EDITOR half: the drop gesture, the `/assets` sheet and
    // the drawer's Import-settings card, over the same panes. Its engine half
    // is `src/ops/gate9_tests.zig`.
    _ = @import("gate9_tests.zig");
    // The chrome the shell opens — the window frame, the preview frame's
    // floating slots, the glass drawer — measured on a rendered frame.
    _ = @import("chrome_tests.zig");
    // The F1 sheet names the engine version, measured through the dump.
    _ = @import("about_version_tests.zig");
    // The editor's icon on its window (Windows, Linux), on a hidden window.
    _ = @import("window_icon_tests.zig");
    // The Phase 10 gate's EDITOR half: the whole collect-and-avoid game built
    // from the drawer, over these same panes. Its engine half is
    // `src/ops/gate10_tests.zig`, whose step 15 is this file.
    _ = @import("gate10_tests.zig");
    // The Phase 12 gate's EDITOR half: `/settings` with a real mouse, the
    // tree's tags, and — skipping by name until their streams land — the
    // prefab drag-out, the `/scenes` sheet and the Environment card. Its
    // engine half is `src/ops/gate12_tests.zig`.
    _ = @import("gate12_tests.zig");
    // The Phase 13 gate's EDITOR half: Record on the bar, Replay, `/test`, Fix
    // it and the console's watch, over these same panes. Its engine half is
    // `src/ops/gate13_tests.zig`.
    _ = @import("gate13_tests.zig");
    // The Phase 14 gate's EDITOR half: `/publish` with a real mouse — the
    // version, the targets, Build, Reveal/Copy, Upload — and the tester and
    // the updater behind it. Its engine half is `src/ops/gate14_tests.zig`.
    _ = @import("gate14_tests.zig");
    // Phase 20's native components, the EDITOR half: a project's Zig played in
    // the preview and shown in the drawer. Its engine half is
    // `src/ops/gate20_native_tests.zig`.
    _ = @import("gate20_native_tests.zig");
    // Phase 22's photo mode: F11 hides the chrome, Shift+F11 captures 4K
    // (docs/RENDERING.md → "Capture"). Its engine half is
    // `src/gpu/capture_render_tests.zig` and the gate `src/gpu/gate22_tests.zig`.
    _ = @import("photo_mode_tests.zig");
    // The Phase 16 gate: the non-developer test from the first launch to the
    // comparison card — a stand-in Claude Code over the real MCP server on
    // the agent's side, real input into both panes on the person's.
    _ = @import("gate16_tests.zig");
    _ = @import("gate16_stand_in_tests.zig");
    // The person's edits told to the agent on its next call, with the same
    // stand-in (docs/HISTORY.md → "The edit trail").
    _ = @import("edit_trail_tests.zig");
    // The same stand-in making its models while Blender is held (docs/ASSETS.md
    // → "Side by side").
    _ = @import("blender_turn_tests.zig");
    // The first hour: the tour over both
    // panes and the example prompts in the empty chat.
    _ = @import("tour.zig");
    _ = @import("prompt_chips.zig");
    // What zigame can do: the sheet, its search, the places it opens and the
    // help button that leads to it.
    _ = @import("features_sheet.zig");
    _ = @import("tips.zig");
    _ = @import("tip_line.zig");
    _ = @import("whats_new.zig");
    _ = @import("feature_door.zig");
    _ = @import("feature_find.zig");
    _ = @import("feature_icons.zig");
    _ = @import("feature_needs.zig");
    _ = @import("help_menu.zig");
    // The log drawer's console, reached only
    // through the preview pane's field.
    _ = @import("console.zig");
    // Errors for humans: the script view, the tree's mark, Explain's
    // read-only turn.
    _ = @import("script_sheet.zig");
    _ = @import("errors_for_humans_tests.zig");
    // The handles have to stay on the thing they are moving, every frame of
    // the drag and not only after the release.
    _ = @import("gizmo_follow_tests.zig");
    // A glTF model is clicked, boxed, dropped on and framed by its measured
    // box, not a stand-in sphere (docs/ASSETS.md -> "The model keys").
    _ = @import("model_pick_tests.zig");
    // The two sheets Phase 10 added over the picture, and the row editor in the
    // property grid — none of which is reached by a plain `@import`.
    _ = @import("input_sheet.zig");
    _ = @import("settings_sheet.zig");
    _ = @import("reactions_editor.zig");
    // The chords that work from anywhere in the window, through both panes.
    _ = @import("window_keys.zig");
    // Phase 13's perf overlay: the panel over the picture, and its gate — a
    // slow script's red budget line as ONE chat card, through both panes.
    _ = @import("perf_overlay.zig");
    _ = @import("gate13_perf_tests.zig");
    // Phase 16's keyboard-only walk: every interactive widget of the shell,
    // reached by Tab, F6 and the arrows.
    _ = @import("keyboard_nav_tests.zig");
    // The interface size and the theme (Phase 16),
    // applied by the frame loop between frames.
    _ = @import("appearance.zig");
    // The high-contrast theme, measured: the token table and every text a
    // pane draws against the surface under it.
    _ = @import("contrast_audit.zig");
    _ = @import("contrast_tests.zig");
}
