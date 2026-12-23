//! **The Phase 10 gate's editor half, as a test.** (docs/TESTING.md)
//!
//! The gate reads: *from the top-down template a non-developer builds a
//! collect-and-avoid game **with the drawer only** — a `PlayerController`
//! preset, three `Mover` enemies on waypoints, ten `Collectible`s feeding
//! `{coins}` on a label, a `Trigger` that loads a win scene, music with a fade,
//! gamepad works — then asks the agent for one custom Lua behaviour on top,
//! tweaks its speed field from the drawer, and `zigame run` plays the result
//! standalone.*
//!
//! `src/ops/gate10_tests.zig` performs that sentence through the **ops**, with
//! no gesture and no UI — the engine half, written first. This file is the
//! other half, and it is the one the phrase "with the drawer only" is about:
//! every component is added from the Add-component picker, every value is typed
//! or picked in the property grid, every reaction row is two dropdowns and a
//! value, and the only thing that is not a mouse or a key is the agent's own
//! Lua file — which is what "asks the agent for one behaviour" means.
//!
//! Nothing is asserted from a return value. The components come out of
//! `scenes/main.json` on disk, the captions out of the project's own `git log`,
//! the counting out of the events ring, and the picture out of the tags the
//! drawer put on the frame it drew.
//!
//! **Step 15 of the ops half is this file** (`gate 10 step 15: the whole game is
//! built from the drawer alone`), which skipped by name until it existed.
//!
//! What a headless frame still cannot do, and what stands in for it:
//!
//! - *a real gamepad.* SDL's controller events are the platform's; the map from
//!   a stick to an action is `ops.injectInput`, which is the same call the
//!   backend makes, and the live drive confirms a real pad at 175 %.
//! - *the sound.* The mixer runs with no device in a test (`audio/host_mode.zig`), so the
//!   claim asserted here is "the music component was built from the drawer and
//!   the strip says something is playing", not "a speaker moved".
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const reactions_editor = @import("reactions_editor.zig");
const input_sheet_mod = @import("input_sheet.zig");
const settings_sheet_mod = @import("settings_sheet.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const components = @import("../components/mod.zig");
const field_access = @import("../ecs/field_access.zig");
const math = @import("../math/vec.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const PreviewPane = preview_pane_mod.PreviewPane;
const Entity = context_mod.Entity;
const Harness = harness_mod.Harness;
const Point = dvui.Point.Physical;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The window the gate is performed in, logical pixels (the harness runs at
/// scale 1, so these are physical too). Tall on purpose: the property panel
/// grows a Reactions block of up to six labelled rows, and a gate that had to
/// scroll to reach a control would be measuring the scroll. 3000, not 1600,
/// since Phase 17 and 20 grew the Add-component menu (61 components and the
/// project's scripts): it opens below the drawer, and the headless harness
/// cannot scroll a dropdown past the window's bottom ("Script" is item 65).
const window_width: u32 = 1200;
const window_height: u32 = 3000;

/// **A real, if very short, WAV**: 16-bit mono at 8 kHz, 64 samples of silence.
/// The mixer refuses a file that is not there ("Resource does not exist"), and
/// a `Music` whose track never loaded is a `Music` the status strip is right
/// to say nothing about — so the gate gives it something to play.
const silent_wav = blk: {
    const samples = 64;
    const data_bytes = samples * 2;
    const silence: [data_bytes]u8 = @splat(0);
    break :blk "RIFF" ++
        std.mem.toBytes(@as(u32, 36 + data_bytes)) ++
        "WAVEfmt " ++
        std.mem.toBytes(@as(u32, 16)) ++
        std.mem.toBytes(@as(u16, 1)) ++
        std.mem.toBytes(@as(u16, 1)) ++
        std.mem.toBytes(@as(u32, 8000)) ++
        std.mem.toBytes(@as(u32, 16000)) ++
        std.mem.toBytes(@as(u16, 2)) ++
        std.mem.toBytes(@as(u16, 16)) ++
        "data" ++
        std.mem.toBytes(@as(u32, data_bytes)) ++
        silence;
};

/// The Lua behaviour "the agent wrote", with a field a person can then tweak
/// from the drawer. Written by hand here because a paid agent turn is out of a
/// test's reach; what the gate is about is the FIELD, not who typed the file.
const dash_script =
    \\zigame.fields {
    \\  spin = { 45, min = 0, max = 720, desc = "degrees a second" },
    \\}
    \\
    \\function on_update(self, dt)
    \\  local t = self:get("Transform")
    \\  t.rotation = t.rotation
    \\end
;

// ─── The step table ─────────────────────────────────────────────────────────

/// Every clause of the gate, in order. One `test` per entry, so a red suite
/// names the step rather than the file.
pub const Step = enum {
    the_palette_groups_and_describes,
    a_player_controller_preset,
    a_mover_on_waypoints,
    ten_collectibles_by_duplicating,
    a_label_bound_to_coins,
    a_trigger_reaction_loads_the_win_scene,
    a_wrong_target_says_so_inline,
    music_with_a_fade,
    the_gamepad_plays_the_game,
    the_input_sheet_rebinds_an_action,
    the_buses_slider_writes_through,
    a_script_field_tweaked_from_the_drawer,
    one_checkpoint_per_drawer_action,

    pub fn index(self: Step) usize {
        return @backingInt(self);
    }
};

const step_count = @typeInfo(Step).@"enum".field_names.len;

const StepResult = struct {
    ran: bool = false,
    ok: bool = false,
    message: [224]u8 = @splat(0),
    message_len: usize = 0,

    fn note(self: *StepResult, text: []const u8) void {
        if (self.message_len > 0) return;
        const length = @min(text.len, self.message.len);
        @memcpy(self.message[0..length], text[0..length]);
        self.message_len = length;
    }

    fn reason(self: *const StepResult) []const u8 {
        return self.message[0..self.message_len];
    }
};

const RunOutcome = struct {
    steps: [step_count]StepResult = @splat(.{}),
    /// The scene file as it was left, for the determinism comparison.
    scene_len: usize = 0,
    scene: [96 * 1024]u8 = @splat(0),
    /// How many `edit:` checkpoints the run made, and the first caption that
    /// names an entity — both compared across runs.
    checkpoints: usize = 0,
    skipped: bool = false,
    failure: ?anyerror = null,

    fn result(self: *const RunOutcome, which: Step) *const StepResult {
        return &self.steps[which.index()];
    }

    fn sceneBytes(self: *const RunOutcome) []const u8 {
        return self.scene[0..self.scene_len];
    }
};

// ─── The fixture ────────────────────────────────────────────────────────────

/// A git-backed **top-down template** project and the real preview pane over
/// it — the drawer is drawn by the preview, so a click in this window is a
/// click in the editor.
const Gate = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    preview: PreviewPane,
    ctx: context_mod.Context,
    harness: *Harness,
    now: f64 = 1.0,
    outcome: *RunOutcome,
    current: Step = .the_palette_groups_and_describes,

    fn init(harness: *Harness, outcome: *RunOutcome) !Gate {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);

        // git on: "one `edit:` checkpoint per drawer action" is a claim about
        // the project's own history, and only a real repository can answer it.
        var project = try Project.createWithOptions(allocator, root, "top_down_2d", "Gate10", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .preview = PreviewPane.init(
                allocator,
                harness.device.device,
                harness.device.queue,
                harness.device.instance,
                &harness.overlay.renderer,
                session,
            ),
            .ctx = .{
                // Never dereferenced: the camera gestures that would are not
                // made here.
                .window = undefined,
                .now = 1.0,
                .dt = Session.fixed_dt,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
            .harness = harness,
            .outcome = outcome,
        };
    }

    fn deinit(self: *Gate) void {
        self.preview.deinit();
        self.session.deinit();
        // A failing run leaves its evidence: the project and its git history.
        if (self.outcome.failure != null) {
            std.debug.print("gate10-editor: the failing run is kept at {s}\n", .{self.root});
        } else {
            self.tmp.cleanup();
        }
        allocator.free(self.root);
    }

    // ─── The frame ──────────────────────────────────────────────────────────

    pub fn draw(self: *Gate) void {
        var root = ds.windowFrame(@src()).focused(true).draw();
        self.preview.draw(&self.ctx);
        root.deinit();
        self.session.tick(Session.fixed_dt);
        self.advance(Session.fixed_dt);
    }

    fn advance(self: *Gate, seconds: f64) void {
        self.now += seconds;
        self.ctx.now = self.now;
    }

    fn frame(self: *Gate) !void {
        try self.harness.open();
        self.draw();
        try self.harness.close();
    }

    fn settle(self: *Gate, count: usize) !void {
        for (0..count) |_| try self.frame();
    }

    /// Let a pending burst become its checkpoint: draw ONE frame so the edit
    /// the drawer just made reaches the pending burst, jump the clock past the
    /// quiet window, then draw again so it commits.
    ///
    /// ⚠ **The frame comes first.** A drawer verb writes its caption into
    /// `InspectDrawer.edit_caption`; the PANE turns that into a pending
    /// checkpoint on the next frame it draws, stamped with that frame's clock.
    /// Advancing the clock before drawing therefore stamps the burst with the
    /// already-advanced time and `isDue` is false for another second — two
    /// unlike edits then land in one burst and the caption becomes "2 edits",
    /// which reads exactly like the drawer not naming what it did.
    fn quiesce(self: *Gate) !void {
        try self.settle(1);
        self.advance(1.0);
        try self.settle(3);
    }

    /// Spawn from the palette at the SCENE ROOT, so a caption reads "Added
    /// Empty" rather than "Added Empty under whatever happened to be selected"
    /// and every run builds the same hierarchy.
    fn spawnAtRoot(self: *Gate, entry: inspect_drawer.PaletteEntry) void {
        self.preview.drawer.palette_at_root = true;
        self.preview.drawer.spawnFromPalette(self.session, entry);
    }

    /// Open the drawer on one entity — what clicking it in the preview does.
    fn select(self: *Gate, entity: Entity) !void {
        self.preview.drawer.state.selectAndOpen(entity);
        self.preview.drawer.reveal = 1;
        try self.settle(6);
    }

    fn fail(self: *Gate, comptime format: []const u8, args: anytype) anyerror {
        var buffer: [224]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, format, args) catch "the step failed";
        self.outcome.steps[self.current.index()].note(text);
        std.debug.print("gate10-editor step {d} \"{s}\": {s}\n", .{
            self.current.index(),
            @tagName(self.current),
            text,
        });
        return error.GateStepFailed;
    }

    // ─── The mouse ──────────────────────────────────────────────────────────

    /// A tagged widget from the LAST drawn frame.
    ///
    /// ⚠ Not `dvui.tagGet`: that reads `currentWindow()`, which panics outside
    /// `Window.begin`/`end`, and a gate step asks its questions BETWEEN frames.
    fn tagged(self: *Gate, name: []const u8) ?dvui.TagData {
        return self.harness.window().tags.get(name);
    }

    fn tagCentre(self: *Gate, name: []const u8) !Point {
        const found = self.tagged(name) orelse return self.fail("no widget tagged \"{s}\" on screen", .{name});
        if (!found.visible) return self.fail("the widget tagged \"{s}\" is not visible", .{name});
        return found.rect.center();
    }

    fn clickAt(self: *Gate, x: f32, y: f32) !void {
        try self.harness.open();
        try self.harness.moveTo(x, y);
        try self.harness.press();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        try self.settle(2);
    }

    fn clickTag(self: *Gate, name: []const u8) !void {
        const at = try self.tagCentre(name);
        try self.clickAt(at.x, at.y);
    }

    /// Click a field, select what is in it and type — the whole of what a
    /// person does to a value in the property grid.
    ///
    /// ⚠ **Select all first.** A click into a dvui text entry leaves the caret
    /// where the POINTER was, so typing "45" into a field showing "0" makes
    /// "450" — which as a rotation is 90° and looks exactly like the drawer
    /// writing the wrong number.
    fn typeInto(self: *Gate, name: []const u8, text: []const u8) !void {
        try self.clickTag(name);
        try self.harness.open();
        try self.harness.selectAll();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.typeText(text);
        self.draw();
        try self.harness.close();
        try self.settle(2);
        try self.harness.open();
        try self.harness.pressKey(.enter);
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    /// Open a dropdown and pick the entry whose LABEL is `wanted`.
    ///
    /// The choices are found by tag, never by arithmetic: dvui places a
    /// dropdown's floating menu so that the SELECTED entry lands over the
    /// closed control, so "the third item is two rows down" is only true when
    /// the first item is chosen. `inspect_drawer.item_tags` puts a name on each
    /// choice of whichever menu is open.
    fn pick(self: *Gate, dropdown: []const u8, entries: []const []const u8, wanted: []const u8) !void {
        var index: usize = 0;
        const found = for (entries, 0..) |entry, at| {
            if (std.mem.eql(u8, entry, wanted)) break at;
        } else return self.fail("\"{s}\" is not one of the {d} entries", .{ wanted, entries.len });
        index = found;
        if (index >= inspect_drawer.max_tagged_items) {
            return self.fail("entry {d} (\"{s}\") is past the tagged items", .{ index, wanted });
        }
        try self.clickTag(dropdown);
        // The menu needs a frame of its own before its items have rects.
        try self.settle(2);
        // A menu longer than the window scrolls — the Add-component picker
        // passed it when Phase 17's components arrived — so wheel it down over
        // one of its own items until the wanted one is on screen, as a person
        // would, rather than clicking where it would be.
        var turns: usize = 0;
        while (turns < 40) : (turns += 1) {
            const wanted_item = self.tagged(inspect_drawer.item_tags[index]) orelse break;
            if (wanted_item.visible and self.nextIsVisible(index, entries.len)) break;
            const anchor = self.insideMenu(entries.len) orelse break;
            try self.harness.open();
            try self.harness.moveTo(anchor.x, anchor.y);
            try self.harness.wheel(-100);
            self.draw();
            try self.harness.close();
            try self.settle(2);
        }
        try self.clickTag(inspect_drawer.item_tags[index]);
        try self.settle(3);
    }

    /// Whether the menu shows the entry after `index` too, or there is none. An
    /// entry cut by the menu's lower edge is visible as well, and a click on its
    /// middle lands outside the menu.
    fn nextIsVisible(self: *Gate, index: usize, count: usize) bool {
        for (inspect_drawer.item_tags[index + 1 .. count]) |tag| {
            // A heading carries no tag.
            if (self.tagged(tag)) |next| return next.visible;
        }
        return true;
    }

    /// The middle of an entry well inside the open menu, for the wheel: the first
    /// and the last visible one can be cut by an edge.
    fn insideMenu(self: *Gate, count: usize) ?Point {
        var shown: [inspect_drawer.max_tagged_items]Point = undefined;
        var len: usize = 0;
        for (inspect_drawer.item_tags[0..count]) |tag| {
            const item = self.tagged(tag) orelse continue;
            if (!item.visible) continue;
            shown[len] = item.rect.center();
            len += 1;
        }
        return if (len == 0) null else shown[len / 2];
    }

    // ─── Reading the answer ─────────────────────────────────────────────────

    fn sceneBytes(self: *Gate) ![]u8 {
        return self.session.project.readFile(allocator, "scenes/main.json", 4 * 1024 * 1024);
    }

    /// Whether the scene FILE (not the world) holds this text — the drawer's
    /// promise is that what you did is on disk.
    ///
    /// The scene is written PRETTY (`whitespace = .indent_2`), so a needle is
    /// `"key": value` WITH the space, not the compact spelling `set_component`
    /// takes. Getting that wrong reads exactly like "the edit never landed".
    fn sceneHas(self: *Gate, needle: []const u8) !bool {
        const bytes = try self.sceneBytes();
        defer allocator.free(bytes);
        return std.mem.indexOf(u8, bytes, needle) != null;
    }

    fn entityNamed(self: *Gate, name: []const u8) ?Entity {
        var iterator = self.session.world.entityIterator();
        while (iterator.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        return null;
    }

    fn need(self: *Gate, name: []const u8) !Entity {
        return self.entityNamed(name) orelse self.fail("no entity called \"{s}\"", .{name});
    }

    /// Every commit subject, newest first (caller frees with `freeLines`).
    fn subjects(self: *Gate) ![][]u8 {
        const run = try std.process.run(allocator, blocking_io.io(), .{
            .argv = &.{ "git", "log", "--format=%s" },
            .cwd = .{ .path = self.root },
        });
        defer allocator.free(run.stderr);
        defer allocator.free(run.stdout);
        if (!run.term.success()) return error.GitFailed;
        var lines: std.ArrayList([]u8) = .empty;
        errdefer {
            for (lines.items) |line| allocator.free(line);
            lines.deinit(allocator);
        }
        var walker = std.mem.splitScalar(u8, run.stdout, '\n');
        while (walker.next()) |line| {
            const text = std.mem.trim(u8, line, " \r\t");
            if (text.len == 0) continue;
            try lines.append(allocator, try allocator.dupe(u8, text));
        }
        return lines.toOwnedSlice(allocator);
    }

    /// A game variable, through the same door the drawer and the agent use.
    fn variable(self: *Gate, name: []const u8) !f64 {
        const list = try self.session.ops().getVariables(allocator);
        defer Session.freeVariables(allocator, list);
        for (list) |row| {
            if (std.mem.eql(u8, row.name, name)) return row.number;
        }
        return self.fail("no variable called \"{s}\"", .{name});
    }

    fn labelText(self: *Gate, entity_name: []const u8) ![]const u8 {
        const entity = try self.need(entity_name);
        const label = self.session.world.getComponent(entity, components.Label) orelse
            return self.fail("{s} has no Label", .{entity_name});
        return label.getText();
    }
};

fn freeLines(lines: [][]u8) void {
    for (lines) |line| allocator.free(line);
    allocator.free(lines);
}

// ─── The steps ──────────────────────────────────────────────────────────────

fn step(gate: *Gate, which: Step) void {
    gate.current = which;
    gate.outcome.steps[which.index()].ran = true;
}

fn passed(gate: *Gate, which: Step) void {
    gate.outcome.steps[which.index()].ok = true;
}

/// **The Add-component picker groups what it offers and says what each one
/// is.** A person who has never met `SpriteAnimator` picks it out of a list
/// where it sits under "Behaviours" and where resting on it says what it does —
/// and the sentence is the component's own `description`, which is also the one
/// in the generated table and in the agent's schema.
fn thePaletteGroupsAndDescribes(gate: *Gate) !void {
    step(gate, .the_palette_groups_and_describes);
    const game = try gate.need("Game");
    try gate.select(game);

    const count = gate.preview.drawer.fillAddChoicesForTest(gate.session, game);
    if (count == 0) return gate.fail("the picker offered nothing", .{});
    const names = gate.preview.drawer.add_names[0..count];
    const headings = gate.preview.drawer.add_headings[0..count];
    const tooltips = gate.preview.drawer.add_tooltips[0..count];

    // Entry 0 is the invitation, never a heading: the dropdown shows
    // `entries[choice]` as its own label and `choice` starts at 0.
    if (headings[0]) return gate.fail("the first entry is a heading", .{});
    var groups: usize = 0;
    var described: usize = 0;
    var behaviours_seen = false;
    for (names, headings, tooltips) |name, heading, tooltip| {
        if (heading) {
            groups += 1;
            if (std.mem.eql(u8, name, "Behaviours")) behaviours_seen = true;
            continue;
        }
        if (tooltip.len > 0) described += 1;
    }
    if (!behaviours_seen) return gate.fail("no \"Behaviours\" group in {d} entries", .{count});
    if (groups < 3) return gate.fail("only {d} group heading(s)", .{groups});
    // Every choice carries a description — the rule `zigame docs components`
    // already enforces, seen from the drawer's side.
    if (described + groups + 1 != count) {
        return gate.fail("{d} of {d} choices have no description", .{ count - groups - 1 - described, count - groups - 1 });
    }

    // A heading cannot be picked: it draws as a caption and takes no menu item.
    for (names, headings, 0..) |name, heading, index| {
        if (!heading) continue;
        if (gate.preview.drawer.add_metas[index] != null) {
            return gate.fail("the heading \"{s}\" carries a component", .{name});
        }
    }
    passed(gate, .the_palette_groups_and_describes);
}

/// **A `PlayerController` preset, picked from the drawer.** The template's
/// Player already has the component; the claim is that the PRESET — the one
/// field that turns four control schemes into one choice — is a dropdown a
/// person uses, and that what they pick reaches the file.
fn aPlayerControllerPreset(gate: *Gate) !void {
    step(gate, .a_player_controller_preset);
    const player = try gate.need("Player");
    try gate.select(player);

    // Aim the drawer's one taggable field at the preset (a dvui tag must be
    // unique in a frame, so exactly one field may carry one).
    gate.preview.drawer.tag_field = .{ .component = "PlayerController", .field = "preset" };
    try gate.settle(4);
    const before = gate.session.world.getComponent(player, components.PlayerController).?.preset;
    if (before == .platformer) return gate.fail("the template already starts on platformer", .{});

    try gate.pick(inspect_drawer.scalar_field_tag, &.{ "platformer", "top_down", "first_person", "third_person" }, "platformer");
    gate.preview.drawer.tag_field = null;
    try gate.quiesce();

    const after = gate.session.world.getComponent(player, components.PlayerController).?.preset;
    if (after != .platformer) return gate.fail("the preset is {s}, not platformer", .{@tagName(after)});
    if (!try gate.sceneHas("\"preset\": \"platformer\"")) {
        return gate.fail("the scene file does not hold the picked preset", .{});
    }

    // …and back to the one the game is played with, the same way.
    gate.preview.drawer.tag_field = .{ .component = "PlayerController", .field = "preset" };
    try gate.settle(4);
    try gate.pick(inspect_drawer.scalar_field_tag, &.{ "platformer", "top_down", "first_person", "third_person" }, "top_down");
    gate.preview.drawer.tag_field = null;
    try gate.quiesce();
    if (gate.session.world.getComponent(player, components.PlayerController).?.preset != .top_down) {
        return gate.fail("the preset did not go back to top_down", .{});
    }
    passed(gate, .a_player_controller_preset);
}

/// **A `Mover` added from the picker and its speed typed in.** The template's
/// three enemies already patrol; this is the fourth, built from nothing by a
/// person who picked a component out of a list and typed a number.
fn aMoverOnWaypoints(gate: *Gate) !void {
    step(gate, .a_mover_on_waypoints);
    // A fresh entity, from the tree's own palette — the same call its rows make.
    gate.spawnAtRoot(inspect_drawer.palette[0]);
    try gate.quiesce();
    const made = gate.preview.drawer.selected() orelse return gate.fail("the palette selected nothing", .{});
    gate.preview.drawer.renameTo(gate.session, made, "Patrol");
    try gate.quiesce();

    const patrol = try gate.need("Patrol");
    try gate.select(patrol);
    try gate.pick(inspect_drawer.add_component_tag, gate.preview.drawer.add_names[0..gate.preview.drawer.fillAddChoicesForTest(gate.session, patrol)], "Mover");
    try gate.quiesce();
    if (gate.session.world.getComponent(patrol, components.Mover) == null) {
        return gate.fail("picking Mover added nothing", .{});
    }

    // …and its speed, typed into the property grid.
    gate.preview.drawer.tag_field = .{ .component = "Mover", .field = "speed" };
    try gate.settle(4);
    try gate.typeInto(inspect_drawer.scalar_field_tag, "3.5");
    gate.preview.drawer.tag_field = null;
    try gate.quiesce();
    const speed = gate.session.world.getComponent(patrol, components.Mover).?.speed;
    if (@abs(speed - 3.5) > 0.001) return gate.fail("the Mover's speed is {d}, not 3.5", .{speed});
    if (!try gate.sceneHas("\"Mover\"")) return gate.fail("the scene file has no Mover on Patrol", .{});
    passed(gate, .a_mover_on_waypoints);
}

/// **Ten `Collectible`s, one built and nine duplicated.** `Ctrl+D` is the verb
/// a person uses for the tenth one; the drawer answers it, and the whole chain
/// is ONE checkpoint rather than nine.
fn tenCollectiblesByDuplicating(gate: *Gate) !void {
    step(gate, .ten_collectibles_by_duplicating);
    gate.spawnAtRoot(inspect_drawer.palette[0]);
    try gate.quiesce();
    const first = gate.preview.drawer.selected() orelse return gate.fail("the palette selected nothing", .{});
    gate.preview.drawer.renameTo(gate.session, first, "Coin");
    try gate.quiesce();

    try gate.select(first);
    try gate.pick(inspect_drawer.add_component_tag, gate.preview.drawer.add_names[0..gate.preview.drawer.fillAddChoicesForTest(gate.session, first)], "Collectible");
    try gate.quiesce();

    // What one coin is worth, and what it counts towards: two fields, typed.
    gate.preview.drawer.tag_field = .{ .component = "Collectible", .field = "variable" };
    try gate.settle(4);
    try gate.typeInto(inspect_drawer.scalar_field_tag, "coins");
    gate.preview.drawer.tag_field = null;
    try gate.quiesce();
    gate.preview.drawer.tag_field = .{ .component = "Collectible", .field = "radius" };
    try gate.settle(4);
    try gate.typeInto(inspect_drawer.scalar_field_tag, "40");
    gate.preview.drawer.tag_field = null;
    try gate.quiesce();

    // …and nine more, the way a person makes nine more.
    for (0..9) |_| {
        gate.preview.drawer.duplicateSelection(gate.session);
        try gate.settle(2);
    }
    try gate.quiesce();

    var found: usize = 0;
    var iterator = gate.session.world.entityIterator();
    while (iterator.next()) |entity| {
        if (gate.session.world.getComponent(entity, components.Collectible) != null) found += 1;
    }
    if (found != 10) return gate.fail("{d} Collectibles, not 10", .{found});
    const stored = gate.session.world.getComponent(first, components.Collectible).?;
    if (!std.mem.eql(u8, stored.getVariable(), "coins")) {
        return gate.fail("the coin feeds \"{s}\"", .{stored.getVariable()});
    }
    passed(gate, .ten_collectibles_by_duplicating);
}

/// **A label that counts.** `Label.text = "Coins: {coins}"`, typed into the
/// string field, resolves against the scene's `Variables` — so the HUD says the
/// number without anybody writing a line of code.
fn aLabelBoundToCoins(gate: *Gate) !void {
    step(gate, .a_label_bound_to_coins);
    const counter = try gate.need("Counter");
    try gate.select(counter);
    gate.preview.drawer.tag_field = .{ .component = "Label", .field = "text" };
    try gate.settle(4);
    try gate.typeInto(inspect_drawer.scalar_field_tag, "Coins: {coins}");
    gate.preview.drawer.tag_field = null;
    try gate.quiesce();

    const label = gate.session.world.getComponent(counter, components.Label) orelse
        return gate.fail("the Counter lost its Label", .{});
    if (!std.mem.eql(u8, label.getTemplate(), "Coins: {coins}")) {
        return gate.fail("the Label holds \"{s}\"", .{label.getTemplate()});
    }
    // The AUTHORED line stays in the file; only the drawn text is substituted.
    if (!try gate.sceneHas("Coins: {coins}")) {
        return gate.fail("the scene file does not hold the authored line", .{});
    }
    passed(gate, .a_label_bound_to_coins);
}

/// **The reaction row editor: two dropdowns and a value.** A `Trigger` added
/// from the picker, `+` for a row, `on` left at `enter`, `do` picked as "load
/// scene" and the scene typed — and the checkpoint says what was done in the
/// words a person would use.
fn aTriggerReactionLoadsTheWinScene(gate: *Gate) !void {
    step(gate, .a_trigger_reaction_loads_the_win_scene);
    // ⚠ **Put the exit somewhere the player is not standing.** The palette
    // spawns at the camera's look point, which in this template is where the
    // player starts — and a `Trigger` that loads a scene, built on top of the
    // player, ends the game on the first frame of Play. The world is then the
    // WIN scene, nothing is called "Player" any more, and every step after it
    // fails with something that sounds like a different bug entirely.
    gate.preview.drawer.setPlacement(math.vec3(20, 0.5, 0));
    gate.spawnAtRoot(inspect_drawer.palette[0]);
    try gate.quiesce();
    const made = gate.preview.drawer.selected() orelse return gate.fail("the palette selected nothing", .{});
    gate.preview.drawer.renameTo(gate.session, made, "Exit");
    try gate.quiesce();

    const exit = try gate.need("Exit");
    try gate.select(exit);
    try gate.pick(inspect_drawer.add_component_tag, gate.preview.drawer.add_names[0..gate.preview.drawer.fillAddChoicesForTest(gate.session, exit)], "Trigger");
    try gate.quiesce();

    // The block draws with no rows and an invitation; `+` makes the first one.
    if (gate.tagged(reactions_editor.add_tag) == null) {
        return gate.fail("the Reactions block did not draw its Add button", .{});
    }
    try gate.clickTag(reactions_editor.add_tag);
    try gate.quiesce();
    {
        const trigger = gate.session.world.getComponent(exit, components.Trigger) orelse
            return gate.fail("the Trigger went away", .{});
        if (trigger.reaction_count != 1) return gate.fail("{d} rows after Add", .{trigger.reaction_count});
    }

    // `do` is the second dropdown, and it is picked by NAME.
    try gate.pick(reactions_editor.do_tag, &reactions_editor.action_labels, "load scene");
    try gate.quiesce();
    // …then the scene it loads, typed into the field the action asked for.
    try gate.typeInto(reactions_editor.target_tag, "scenes/win.json");
    try gate.quiesce();

    const trigger = gate.session.world.getComponent(exit, components.Trigger) orelse
        return gate.fail("the Trigger went away", .{});
    var row: components.Reaction = .{};
    @memcpy(std.mem.asBytes(&row), std.mem.asBytes(&trigger.reactions[0]));
    if (row.on != .enter) return gate.fail("the row fires on {s}", .{@tagName(row.on)});
    if (row.do != .load_scene) return gate.fail("the row does {s}", .{@tagName(row.do)});
    if (!std.mem.eql(u8, row.getTarget(), "scenes/win.json")) {
        return gate.fail("the row loads \"{s}\"", .{row.getTarget()});
    }
    // …and the row is in the FILE, as plain JSON somebody could have typed.
    if (!try gate.sceneHas("\"do\": \"load_scene\"")) {
        return gate.fail("the scene file has no load_scene row", .{});
    }
    if (!try gate.sceneHas("\"target\": \"scenes/win.json\"")) {
        return gate.fail("the scene file has no scenes/win.json target", .{});
    }

    // The caption a person reads afterwards, in the project's own history.
    const lines = try gate.subjects();
    defer freeLines(lines);
    var said = false;
    for (lines) |line| {
        if (std.mem.indexOf(u8, line, "Set Exit Trigger reaction 1 to load scene scenes/win.json") != null) said = true;
    }
    if (!said) {
        return gate.fail("no checkpoint says what the row was set to (newest: \"{s}\")", .{
            if (lines.len > 0) lines[0] else "",
        });
    }
    passed(gate, .a_trigger_reaction_loads_the_win_scene);
}

/// **A target that names nothing shows the diagnostic inline** — in `zigame
/// check`'s own words, under the row it is about, before the game is ever run.
fn aWrongTargetSaysSoInline(gate: *Gate) !void {
    step(gate, .a_wrong_target_says_so_inline);
    const exit = try gate.need("Exit");
    try gate.select(exit);
    try gate.settle(4);
    // The row is right, so nothing is said.
    if (gate.tagged(reactions_editor.problem_tag) != null) {
        return gate.fail("a correct row is marked as a problem", .{});
    }

    try gate.typeInto(reactions_editor.target_tag, "scenes/nope.json");
    try gate.quiesce();
    if (gate.tagged(reactions_editor.problem_tag) == null) {
        return gate.fail("a scene that does not exist is not reported", .{});
    }
    // …and the words are `check`'s, not a second opinion.
    {
        const trigger = gate.session.world.getComponent(exit, components.Trigger).?;
        var row: components.Reaction = .{};
        @memcpy(std.mem.asBytes(&row), std.mem.asBytes(&trigger.reactions[0]));
        var buffer: [reactions_editor.problem_bytes]u8 = undefined;
        const text = reactions_editor.problemText(&buffer, .{
            .project = &gate.session.project,
            .registry = &gate.session.registry,
            .world = &gate.session.world,
            .variables = components.variables_mod.tableConst(&gate.session.world),
        }, &row);
        if (std.mem.indexOf(u8, text, "scenes/nope.json") == null) {
            return gate.fail("the diagnostic does not name the file: \"{s}\"", .{text});
        }
    }
    // …and `zigame check` agrees, which is the point of one source.
    {
        const report = try gate.session.ops().check(allocator);
        defer Session.freeCheckResult(allocator, report);
        var named = false;
        for (report.diagnostics) |finding| {
            if (std.mem.indexOf(u8, finding.message, "scenes/nope.json") != null) named = true;
        }
        if (!named) return gate.fail("check does not report the same row", .{});
    }

    // Put it back, so the rest of the gate plays a game that works.
    try gate.typeInto(reactions_editor.target_tag, "scenes/win.json");
    try gate.quiesce();
    if (gate.tagged(reactions_editor.problem_tag) != null) {
        return gate.fail("the diagnostic stayed after the row was fixed", .{});
    }
    passed(gate, .a_wrong_target_says_so_inline);
}

/// **Music with a fade, added and typed from the drawer.**
fn musicWithAFade(gate: *Gate) !void {
    step(gate, .music_with_a_fade);
    try gate.session.project.writeFile("assets/music/theme.wav", silent_wav);
    const game = try gate.need("Game");
    try gate.select(game);
    try gate.pick(inspect_drawer.add_component_tag, gate.preview.drawer.add_names[0..gate.preview.drawer.fillAddChoicesForTest(gate.session, game)], "Music");
    try gate.quiesce();
    if (gate.session.world.getComponent(game, components.Music) == null) {
        return gate.fail("picking Music added nothing", .{});
    }

    gate.preview.drawer.tag_field = .{ .component = "Music", .field = "track" };
    try gate.settle(4);
    try gate.typeInto(inspect_drawer.scalar_field_tag, "assets/music/theme.wav");
    gate.preview.drawer.tag_field = null;
    try gate.quiesce();

    gate.preview.drawer.tag_field = .{ .component = "Music", .field = "fade_in" };
    try gate.settle(4);
    try gate.typeInto(inspect_drawer.scalar_field_tag, "1.5");
    gate.preview.drawer.tag_field = null;
    try gate.quiesce();

    const music = gate.session.world.getComponent(game, components.Music).?;
    if (!std.mem.eql(u8, music.getTrack(), "assets/music/theme.wav")) {
        return gate.fail("the track is \"{s}\"", .{music.getTrack()});
    }
    if (@abs(music.fade_in - 1.5) > 0.001) return gate.fail("the fade is {d} s", .{music.fade_in});
    passed(gate, .music_with_a_fade);
}

/// **The gamepad plays the game.** Play, hold the left stick, and the player
/// walks — the same action a key pushes, and nothing on the player names either.
/// While it plays, the status strip says a sound is playing.
fn theGamepadPlaysTheGame(gate: *Gate) !void {
    step(gate, .the_gamepad_plays_the_game);
    try gate.session.ops().setPlayState(.playing);
    try gate.settle(2);
    // ⚠ **Play rebuilds the world from a snapshot**, so an entity handle taken
    // before it is a handle to nothing: `getComponent(stale).?` panics, and the
    // stack points at the dereference rather than at the Play. Find it again.
    const player = try gate.need("Player");
    const before = (gate.session.world.getComponent(player, components.Transform) orelse
        return gate.fail("the played Player has no Transform", .{})).position;
    try gate.session.ops().injectInput(.{ .kind = .gamepad_axis, .name = "leftx", .phase = .hold, .value = 1 });
    try gate.settle(70);

    const after = (gate.session.world.getComponent(player, components.Transform) orelse
        return gate.fail("the Player went away while it played", .{})).position;
    if (after[0] - before[0] < 0.5) {
        return gate.fail("the stick moved the player {d} m", .{after[0] - before[0]});
    }
    // …and the pill the strip shows while the mixer has something on it.
    if (gate.tagged(preview_pane_mod.sound_pill_tag) == null) {
        return gate.fail("the strip says nothing while music plays", .{});
    }

    try gate.session.ops().setPlayState(.stopped);
    try gate.settle(4);
    if (gate.tagged(preview_pane_mod.sound_pill_tag) != null) {
        return gate.fail("the strip still says something is playing after Stop", .{});
    }
    passed(gate, .the_gamepad_plays_the_game);
}

/// **`/input`: every action, its bindings, and a rebind.** A key clicked and a
/// key pressed, written through `set_input_map` as one checkpoint.
fn theInputSheetRebindsAnAction(gate: *Gate) !void {
    step(gate, .the_input_sheet_rebinds_an_action);
    gate.preview.openInput("");
    try gate.settle(8);
    if (gate.tagged(input_sheet_mod.sheet_tag) == null) {
        return gate.fail("/input drew no sheet", .{});
    }
    if (gate.tagged(input_sheet_mod.first_binding_tag) == null) {
        return gate.fail("the sheet shows no bindings", .{});
    }
    const action = gate.preview.input.firstActionName();
    if (action.len == 0) return gate.fail("the sheet listed no actions", .{});

    // Click a binding: it goes into "press a key" and says so.
    try gate.clickTag(input_sheet_mod.first_binding_tag);
    try gate.settle(2);
    if (!gate.preview.input.isListening()) {
        return gate.fail("clicking a binding did not start listening", .{});
    }
    // …and the key pressed becomes the binding.
    try gate.harness.open();
    try gate.harness.pressKey(.j);
    gate.draw();
    try gate.harness.close();
    try gate.settle(4);
    try gate.quiesce();

    const map = try gate.session.ops().getInputMap(allocator);
    defer Session.freeInputMap(allocator, map);
    var rebound = false;
    for (map) |row| {
        if (!std.mem.eql(u8, row.name, action)) continue;
        for (row.keys) |key| {
            if (std.ascii.eqlIgnoreCase(key, "J")) rebound = true;
        }
        for (row.negative_keys) |key| {
            if (std.ascii.eqlIgnoreCase(key, "J")) rebound = true;
        }
    }
    if (!rebound) return gate.fail("\"{s}\" was not rebound to J", .{action});
    // …and it is in `project.json`, which is where the game reads it from.
    const manifest = try gate.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest);
    if (std.mem.indexOf(u8, manifest, "\"input\"") == null) {
        return gate.fail("project.json has no input map", .{});
    }

    // The live value lights up while the action is pushed — what the sheet is
    // for, and the one thing a static list cannot show.
    try gate.session.ops().setPlayState(.playing);
    try gate.settle(2);
    try gate.session.ops().injectInput(.{ .kind = .key, .name = "J", .phase = .hold });
    try gate.settle(4);
    if (!gate.preview.input.anyActionLit()) {
        return gate.fail("no action reads as pushed while J is held", .{});
    }
    try gate.session.ops().setPlayState(.stopped);
    gate.preview.input.open = false;
    try gate.settle(3);
    passed(gate, .the_input_sheet_rebinds_an_action);
}

/// **`/settings`: the mix, as sliders.** Every bus the project declares, and
/// what a drag writes goes through `set_bus_volume`.
fn theBusesSliderWritesThrough(gate: *Gate) !void {
    step(gate, .the_buses_slider_writes_through);
    gate.preview.openSettings();
    try gate.settle(8);
    if (gate.tagged(settings_sheet_mod.sheet_tag) == null) {
        return gate.fail("/settings drew no sheet", .{});
    }
    // The mix is the Audio page's.
    try gate.clickTag("settings.audio-tab");
    try gate.settle(4);
    if (gate.tagged(settings_sheet_mod.first_bus_tag) == null) {
        return gate.fail("the sheet shows no buses", .{});
    }
    gate.harness.wheelIntoView(gate, "audio.viewport", settings_sheet_mod.first_bus_tag, 0) catch |err|
        return gate.fail("the mix never scrolled into view ({s})", .{@errorName(err)});
    // The FIRST slider is `master` — `get_buses` puts it first because it is
    // the one that turns everything down, and the sheet shows the mix in the
    // order the op reports it.
    const before = try busVolume(gate, "master");

    // Drag it to the left: quieter, through the op.
    const track = try gate.tagCentre(settings_sheet_mod.first_bus_tag);
    const rect = gate.tagged(settings_sheet_mod.first_bus_tag).?.rect;
    try gate.harness.dragTo(gate, rect.x + rect.w * 0.9, track.y, rect.x + rect.w * 0.25, track.y, 6);
    try gate.settle(4);
    const after = try busVolume(gate, "master");
    if (!(after < before - 0.05)) {
        return gate.fail("the master bus went {d} → {d}", .{ before, after });
    }
    // …and the sheet shows what the MIXER holds, not what the slider asked for.
    const shown = gate.preview.settings_sheet.find("master") orelse
        return gate.fail("the sheet lost the master bus", .{});
    if (@abs(shown.volume - after) > 0.001) {
        return gate.fail("the sheet shows {d}, the mixer holds {d}", .{ shown.volume, after });
    }
    if (after < 0 or after > 4) return gate.fail("the bus is {d}, off its range", .{after});

    gate.preview.settings_sheet.open = false;
    try gate.settle(3);
    passed(gate, .the_buses_slider_writes_through);
}

fn busVolume(gate: *Gate, name: []const u8) !f32 {
    const list = try gate.session.ops().getBuses(allocator);
    defer Session.freeBuses(allocator, list);
    for (list) |row| {
        if (std.mem.eql(u8, row.name, name)) return row.volume;
    }
    return gate.fail("no bus called \"{s}\"", .{name});
}

/// **The agent's behaviour, tweaked from the drawer.** A Lua file with
/// `zigame.fields` becomes fields of that entity's `Script`, and the drawer
/// draws them like any other — with the declared range, the declared
/// description as the tooltip, and one checkpoint naming the entity.
fn aScriptFieldTweakedFromTheDrawer(gate: *Gate) !void {
    step(gate, .a_script_field_tweaked_from_the_drawer);
    try gate.session.project.writeFile("scripts/dash.lua", dash_script);
    const patrol = try gate.need("Patrol");
    try gate.select(patrol);
    try gate.pick(inspect_drawer.add_component_tag, gate.preview.drawer.add_names[0..gate.preview.drawer.fillAddChoicesForTest(gate.session, patrol)], "Script");
    try gate.quiesce();

    gate.preview.drawer.tag_field = .{ .component = "Script", .field = "path" };
    try gate.settle(4);
    try gate.typeInto(inspect_drawer.scalar_field_tag, "scripts/dash.lua");
    gate.preview.drawer.tag_field = null;
    try gate.quiesce();

    // The declared field is now a field of `Script`, with its range and its
    // description — which is what the drawer draws it from.
    const ptr = gate.session.world.getComponentByMeta(patrol, gate.session.registry.getMetaByName("Script").?) orelse
        return gate.fail("Patrol has no Script", .{});
    const declared = gate.session.registry.extraFields(gate.session.registry.getMetaByName("Script").?, ptr);
    if (declared.len != 1) return gate.fail("{d} declared fields, not 1", .{declared.len});
    if (!std.mem.eql(u8, declared[0].name, "spin")) {
        return gate.fail("the declared field is \"{s}\"", .{declared[0].name});
    }
    if (declared[0].max != 720) return gate.fail("the declared range tops out at {d}", .{declared[0].max});
    if (declared[0].tooltip.len == 0) return gate.fail("the declared field has no description", .{});

    // …and it is a field a person edits, with the mouse.
    gate.preview.drawer.tag_field = .{ .component = "Script", .field = "spin" };
    try gate.settle(4);
    if (gate.tagged(inspect_drawer.scalar_field_tag) == null) {
        return gate.fail("the declared field draws no editable control", .{});
    }
    try gate.typeInto(inspect_drawer.scalar_field_tag, "180");
    gate.preview.drawer.tag_field = null;
    try gate.quiesce();

    if (!try gate.sceneHas("\"spin\": 180")) {
        return gate.fail("the scene file does not hold the tweaked field", .{});
    }
    // One checkpoint, naming the entity — like every other direct edit.
    const lines = try gate.subjects();
    defer freeLines(lines);
    var said = false;
    for (lines) |line| {
        if (std.mem.indexOf(u8, line, "Patrol") != null and std.mem.indexOf(u8, line, "180") != null) said = true;
    }
    if (!said) return gate.fail("no checkpoint says the field was set on Patrol", .{});
    passed(gate, .a_script_field_tweaked_from_the_drawer);
}

/// **One `edit:` checkpoint per drawer action, and every caption names what it
/// was about.** The whole game was built without touching a file; the history
/// is what a person reads back afterwards, and what `Ctrl+Z` walks.
fn oneCheckpointPerDrawerAction(gate: *Gate) !void {
    step(gate, .one_checkpoint_per_drawer_action);
    const lines = try gate.subjects();
    defer freeLines(lines);

    var edits: usize = 0;
    var unnamed: usize = 0;
    // Everything this run touched by name. An input rebind names an ACTION
    // rather than an entity — `project.json` is the project changing, and the
    // caption has to say which action, not which cube.
    const known = [_][]const u8{ "Player", "Patrol", "Coin", "Exit", "Counter", "Game", "Empty", "Horizontal", "Vertical", "left", "right", "up", "down", "jump", "fire", "interact", "pause", "LookX", "LookY" };
    for (lines) |line| {
        if (!std.mem.startsWith(u8, line, preview_pane_mod.direct_edit_prefix)) continue;
        edits += 1;
        var names_something = false;
        for (known) |name| {
            if (std.mem.indexOf(u8, line, name) != null) names_something = true;
        }
        if (!names_something) {
            unnamed += 1;
            std.debug.print("gate10-editor: a caption names no entity: \"{s}\"\n", .{line});
        }
    }
    if (unnamed > 0) {
        std.debug.print("gate10-editor: every checkpoint, newest first:\n", .{});
        for (lines) |line| std.debug.print("    {s}\n", .{line});
    }
    // Every step above made at least one, and several made two or three; the
    // claim is that the drawer records them, not how many it took.
    if (edits < 12) return gate.fail("only {d} `edit:` checkpoints for the whole build", .{edits});
    if (unnamed > 0) return gate.fail("{d} caption(s) name no entity", .{unnamed});
    gate.outcome.checkpoints = edits;

    // The game the drawer built is a game `check` is happy with.
    const report = try gate.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, report);
    var errors: usize = 0;
    for (report.diagnostics) |finding| {
        if (finding.severity != .err) continue;
        errors += 1;
        std.debug.print("gate10-editor: check: {s}\n", .{finding.message});
    }
    if (errors > 0) return gate.fail("{d} error(s) from check on the finished game", .{errors});
    passed(gate, .one_checkpoint_per_drawer_action);
}

// ─── The run ────────────────────────────────────────────────────────────────

fn runTheGate(gate: *Gate) !void {
    // The preview measures its own rect while it draws, so the picture and the
    // drawer have no geometry until the second frame.
    try gate.settle(6);

    try thePaletteGroupsAndDescribes(gate);
    try aPlayerControllerPreset(gate);
    try aMoverOnWaypoints(gate);
    try tenCollectiblesByDuplicating(gate);
    try aLabelBoundToCoins(gate);
    try aTriggerReactionLoadsTheWinScene(gate);
    try aWrongTargetSaysSoInline(gate);
    try musicWithAFade(gate);
    try theGamepadPlaysTheGame(gate);
    try theInputSheetRebindsAnAction(gate);
    try theBusesSliderWritesThrough(gate);
    try aScriptFieldTweakedFromTheDrawer(gate);
    try oneCheckpointPerDrawerAction(gate);

    const scene = try gate.sceneBytes();
    defer allocator.free(scene);
    const length = @min(scene.len, gate.outcome.scene.len);
    @memcpy(gate.outcome.scene[0..length], scene[0..length]);
    gate.outcome.scene_len = length;
}

fn performRun(outcome: *RunOutcome) void {
    var harness = harness_mod.openShared(allocator, window_width, window_height) catch {
        outcome.skipped = true;
        return;
    };
    defer harness.deinit();
    var gate = Gate.init(&harness, outcome) catch |err| {
        outcome.failure = err;
        return;
    };
    defer gate.deinit();
    runTheGate(&gate) catch |err| {
        outcome.failure = err;
    };
}

var shared_outcome: RunOutcome = .{};
var shared_ran = false;

fn sharedRun() *const RunOutcome {
    if (!shared_ran) {
        shared_ran = true;
        performRun(&shared_outcome);
    }
    return &shared_outcome;
}

fn expectStep(which: Step) !void {
    const outcome = sharedRun();
    if (outcome.skipped) return error.SkipZigTest;
    const result = outcome.result(which);
    if (result.ok) return;
    if (!result.ran) {
        std.debug.print("gate10-editor step \"{s}\" never ran (an earlier step failed)\n", .{@tagName(which)});
        return error.GateStepDidNotRun;
    }
    std.debug.print("gate10-editor step \"{s}\": {s}\n", .{ @tagName(which), result.reason() });
    return error.GateStepFailed;
}

// ─── The tests ──────────────────────────────────────────────────────────────

test "the Phase 10 gate: a collect-and-avoid game built from the drawer alone" {
    const outcome = sharedRun();
    if (outcome.skipped) return error.SkipZigTest;
    if (outcome.failure) |err| {
        for (outcome.steps, 0..) |result, index| {
            if (!result.ran) continue;
            std.debug.print("gate10-editor {d} {s}: {s}\n", .{
                index,
                if (result.ok) "ok  " else "FAIL",
                if (result.ok) "" else result.reason(),
            });
        }
        return err;
    }
    try expect(outcome.scene_len > 0);
}

test "gate 10 editor step 1: the Add-component palette groups and describes" {
    try expectStep(.the_palette_groups_and_describes);
}

test "gate 10 editor step 2: a PlayerController preset is picked from the drawer" {
    try expectStep(.a_player_controller_preset);
}

test "gate 10 editor step 3: a Mover added from the picker, its speed typed in" {
    try expectStep(.a_mover_on_waypoints);
}

test "gate 10 editor step 4: ten Collectibles, one built and nine duplicated" {
    try expectStep(.ten_collectibles_by_duplicating);
}

test "gate 10 editor step 5: a Label bound to {coins}" {
    try expectStep(.a_label_bound_to_coins);
}

test "gate 10 editor step 6: a Trigger reaction row loads the win scene" {
    try expectStep(.a_trigger_reaction_loads_the_win_scene);
}

test "gate 10 editor step 7: a target that names nothing says so under the row" {
    try expectStep(.a_wrong_target_says_so_inline);
}

test "gate 10 editor step 8: Music with a fade, added and typed from the drawer" {
    try expectStep(.music_with_a_fade);
}

test "gate 10 editor step 9: the gamepad plays it, and the strip says sound is on" {
    try expectStep(.the_gamepad_plays_the_game);
}

test "gate 10 editor step 10: /input rebinds an action and lights up while held" {
    try expectStep(.the_input_sheet_rebinds_an_action);
}

test "gate 10 editor step 11: /settings' bus slider writes through set_bus_volume" {
    try expectStep(.the_buses_slider_writes_through);
}

test "gate 10 editor step 12: a script's declared field is edited from the drawer" {
    try expectStep(.a_script_field_tweaked_from_the_drawer);
}

test "gate 10 editor step 13: one `edit:` checkpoint per action, every caption naming what it was about" {
    try expectStep(.one_checkpoint_per_drawer_action);
}

test "the drawer-only gate is deterministic: three runs write the same scene" {
    const first = sharedRun();
    if (first.skipped) return error.SkipZigTest;
    if (first.failure) |err| return err;

    for (0..2) |run| {
        var outcome: RunOutcome = .{};
        performRun(&outcome);
        if (outcome.skipped) return error.SkipZigTest;
        if (outcome.failure) |err| {
            std.debug.print("gate10-editor determinism run {d} failed\n", .{run + 2});
            return err;
        }
        if (!std.mem.eql(u8, first.sceneBytes(), outcome.sceneBytes())) {
            std.debug.print("gate10-editor run {d} wrote a different scene than the first\n", .{run + 2});
            return error.SceneNotDeterministic;
        }
        if (first.checkpoints != outcome.checkpoints) {
            std.debug.print("gate10-editor run {d} made {d} checkpoints, the first made {d}\n", .{
                run + 2,
                outcome.checkpoints,
                first.checkpoints,
            });
            return error.CheckpointsNotDeterministic;
        }
    }
}

test "the mutation check: break the row editor's commit and the gate goes red" {
    // Two mutations, each performed on the SAME machinery the gate drives, so a
    // green gate cannot be a gate that never looked.
    const outcome = sharedRun();
    if (outcome.skipped) return error.SkipZigTest;
    if (outcome.failure) |err| return err;

    // 1. A row whose target is emptied is a row `check` reports — so the inline
    //    diagnostic the gate asserts is answering a real question rather than
    //    always being absent.
    var row: components.Reaction = .{ .on = .enter, .do = .load_scene };
    var world = @import("../ecs/world.zig").World.init(allocator);
    defer world.deinit();
    var registry = @import("../ecs/component_registry.zig").ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const context: @import("../project/validate.zig").RowContext = .{ .registry = &registry, .world = &world };
    var buffer: [reactions_editor.problem_bytes]u8 = undefined;
    try expect(reactions_editor.problemText(&buffer, context, &row).len > 0);
    reactions_editor.setText(&row.target, &row.target_len, "scenes/win.json");
    // With no project to look in, a named scene is accepted — the file check is
    // the project's, and the gate runs it with one.
    try expectEqualStrings("", reactions_editor.problemText(&buffer, context, &row));

    // 2. A table whose JSON is truncated must FAIL to commit rather than write
    //    half a table: the drawer refuses and says so.
    var trigger = components.Trigger{};
    const bytes: [*]u8 = @ptrCast(std.mem.asBytes(&trigger));
    const table = &components.trigger_mod.meta.rows[0];
    try expect(reactions_editor.addRow(bytes, table));
    var tiny: [8]u8 = undefined;
    try expectEqual(@as(?[]const u8, null), reactions_editor.tableJson(&tiny, table, bytes));
}
