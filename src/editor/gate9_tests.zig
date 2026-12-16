//! **The Phase 9 gate's editor half, as a test.** (docs/ASSETS.md, docs/TESTING.md)
//!
//! The gate reads: *drop a PNG, a GLB and a WAV from the desktop onto the
//! preview. The sprite appears where it was dropped, the model stands on the
//! ground with its texture and casts a shadow, the sound plays when the agent
//! is asked to "play it on click"; `/assets` shows three files with one user
//! each; the project folder holds only plain files and the agent's next
//! `list_entities` sees all three.*
//!
//! `src/ops/gate9_tests.zig` performs that sentence through the **ops**, with
//! no gesture and no UI — the engine half, written first on purpose. This file
//! is the other half: the same three files arrive by the **drop gesture**, on a
//! real `PreviewPane` in a real dvui frame, and the `/assets` sheet and the
//! drawer's Import-settings card are driven with a real mouse.
//!
//! Nothing is asserted from a return value. The positions come out of
//! `scenes/main.json` on disk, the captions out of the project's own `git log`,
//! the file list out of `ops.listAssets`, the sound out of the event ring, and
//! the sidecar out of the file the person can open in a text editor.
//!
//! **The drop itself is `PreviewPane.dropFiles(paths, point)`** — one function,
//! which the SDL backend feeds live (`ds.drop`, `src/game.zig`) and this test
//! calls with synthetic paths. So the code under test is the code that runs,
//! and a headless machine can perform the whole gesture.
//!
//! What a headless frame still cannot do, and what stands in for it:
//!
//! - *a real drag from a real desktop.* SDL's drop events are the platform's;
//!   the collector that turns them into `(paths, point)` is unit-tested in
//!   dvui-ds (`platform/drop_tests.zig`) and the live drive confirms the
//!   gesture end to end at 175 %.
//! - *the shadow.* The engine half's pixel test already renders the model and
//!   counts the pixels that got darker; repeating it here would measure the
//!   same renderer twice.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const assets_sheet_mod = @import("assets_sheet.zig");
const import_card = @import("import_card.zig");
const import_settings = @import("../assets/import_settings.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const components = @import("../components/mod.zig");
const fixtures = @import("../assets/fixtures.zig");
const blocking_io = @import("../util/blocking_io.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const Transform = @import("../math/transform.zig").Transform;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const PreviewPane = preview_pane_mod.PreviewPane;
const Entity = context_mod.Entity;
const Harness = harness_mod.Harness;
const Point = dvui.Point.Physical;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// The window the gate is performed in, logical pixels (the harness runs at
/// scale 1, so these are physical too). The preview takes all of it: this gate
/// is about the picture, the drawer over it and one sheet.
///
/// **Tall on purpose.** The Import-settings card is the LAST card in the
/// property panel, and in an 800-pixel window it lands behind the drawer's
/// footer: the panel's content (652 px for a plane with a picture on it) is
/// longer than its viewport (488 px), and the wheel does not bring it back —
/// measured with `zigame ui dump` while writing this gate. That is a real
/// defect of a SHORT drawer and it is written up as one; it is not what this
/// gate is about, so the gate gives the panel room the way a maximised editor
/// does.
const window_width: u32 = 1200;
const window_height: u32 = 1400;

/// The Khronos sample the engine half imports, so both halves drop the same
/// real-world glTF.
const fox_glb = @embedFile("../assets/fixtures/Fox.glb");

/// **A real, if very short, WAV**: 16-bit mono at 8 kHz, 64 samples of silence.
/// The engine half's gate only needs a header the importer accepts; this one is
/// also handed to the mixer when the script plays it, and a file with no `data`
/// chunk fails to decode there.
const wav_bytes = blk: {
    const samples = 64;
    const data_bytes = samples * 2;
    const silence: [data_bytes]u8 = @splat(0);
    break :blk "RIFF" ++
        std.mem.toBytes(@as(u32, 36 + data_bytes)) ++
        "WAVEfmt " ++
        std.mem.toBytes(@as(u32, 16)) ++ // the fmt chunk's size
        std.mem.toBytes(@as(u16, 1)) ++ // PCM
        std.mem.toBytes(@as(u16, 1)) ++ // mono
        std.mem.toBytes(@as(u32, 8000)) ++ // samples a second
        std.mem.toBytes(@as(u32, 16000)) ++ // bytes a second
        std.mem.toBytes(@as(u16, 2)) ++ // block align
        std.mem.toBytes(@as(u16, 16)) ++ // bits a sample
        "data" ++
        std.mem.toBytes(@as(u32, data_bytes)) ++
        silence;
};

/// A script that plays the dropped clip on a click — what "ask the agent to
/// play it on click" produces, written by hand here because a paid agent turn
/// is out of a test's reach.
///
/// ⚠ It **emits** as well as playing, and the emit is what the gate asserts.
/// `zigame.audio.play` deliberately does not write an event: a machine with no
/// sound device must still play the game, so the binding is silent on every
/// failure (`scripting/bindings.zig`). The claim being tested is *the click
/// reached the script and it asked for the clip* — the mixer's own behaviour is
/// docs/AUDIO.md's, and asserting audio in a test with no device would be
/// asserting nothing.
const click_script =
    \\function on_update(self, dt)
    \\  if zigame.input.pressed("Mouse1") then
    \\    zigame.audio.play("assets/sounds/coin.wav")
    \\    zigame.emit("coin:played")
    \\  end
    \\end
;

// ─── The step table ─────────────────────────────────────────────────────────

/// Every clause of the gate, in order. One `test` per entry, so a red suite
/// names the step rather than the file.
pub const Step = enum {
    hover_says_what_will_happen,
    drop_the_png,
    drop_the_glb,
    drop_the_wav,
    the_sound_plays_on_click,
    the_assets_sheet_lists_three,
    the_sheet_selects_the_users,
    the_sidecar_card_writes_one_key,
    plain_files_only,
    list_entities_sees_all_three,
    three_edit_checkpoints,
    a_sprite_in_a_2d_scene,

    pub fn index(self: Step) usize {
        return @backingInt(self);
    }
};

const step_count = @typeInfo(Step).@"enum".field_names.len;

const StepResult = struct {
    ran: bool = false,
    ok: bool = false,
    message: [192]u8 = @splat(0),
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
    scene: [64 * 1024]u8 = @splat(0),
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

/// A git-backed sandbox project, a scratch folder OUTSIDE it holding the files
/// being dropped in (an import's source always lives elsewhere), and the real
/// preview pane over the session.
const Gate = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    outside: []u8,
    session: *Session,
    preview: PreviewPane,
    ctx: context_mod.Context,
    harness: *Harness,
    now: f64 = 1.0,
    outcome: *RunOutcome,
    current: Step = .hover_says_what_will_happen,

    fn init(harness: *Harness, outcome: *RunOutcome) !Gate {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        const outside = try std.fs.path.join(allocator, &.{ buffer[0..length], "desktop" });
        errdefer allocator.free(outside);
        try std.Io.Dir.cwd().createDirPath(blocking_io.io(), outside);

        // git on: a drop's evidence is the project's own history.
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "Gate9", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{
            .tmp = tmp,
            .root = root,
            .outside = outside,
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
        // A failing run leaves its evidence: the project, its git history and
        // the files that were dropped into it.
        if (self.outcome.failure != null) {
            std.debug.print("gate9: the failing run is kept at {s}\n", .{self.root});
        } else {
            self.tmp.cleanup();
        }
        allocator.free(self.root);
        allocator.free(self.outside);
    }

    // ─── The frame ──────────────────────────────────────────────────────────

    /// The preview pane inside the shell's own window frame — the same two
    /// hairlines and padding every edge is measured from, so a point named here
    /// is a point the editor draws at.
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

    /// Let a pending burst become its checkpoint: jump the clock past the quiet
    /// window and draw.
    fn quiesce(self: *Gate) !void {
        self.advance(1.0);
        try self.settle(3);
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

    fn fail(self: *Gate, comptime format: []const u8, args: anytype) anyerror {
        var buffer: [192]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, format, args) catch "the step failed";
        self.outcome.steps[self.current.index()].note(text);
        std.debug.print("gate9 step {d} \"{s}\": {s}\n", .{
            self.current.index(),
            @tagName(self.current),
            text,
        });
        return error.GateStepFailed;
    }

    // ─── Reading the answer ─────────────────────────────────────────────────

    /// Put `bytes` on the "desktop" and return the absolute path (caller frees).
    fn onDesktop(self: *Gate, name: []const u8, bytes: []const u8) ![]u8 {
        const path = try std.fs.path.join(allocator, &.{ self.outside, name });
        errdefer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = bytes });
        return path;
    }

    /// The centre of the picture.
    fn pictureCentre(self: *Gate) !Point {
        const rect = self.preview.content_rect orelse return self.fail("the preview never reported a rect", .{});
        return .{ .x = rect.x + rect.w / 2, .y = rect.y + rect.h * 0.62 };
    }

    /// Aim at the actual object, not a fixed viewport fraction that may only
    /// intersect its former oversized pick sphere.
    fn entityPoint(self: *Gate, name: []const u8) !Point {
        const entity = self.entityNamed(name) orelse return self.fail("no entity called {s}", .{name});
        const rect = self.preview.content_rect orelse return self.fail("the preview never reported a rect", .{});
        const matrices = self.preview.scene.cameraMatrices(rect.w / rect.h);
        const view: @import("gizmo.zig").View = .{
            .view = matrices.view,
            .proj = matrices.proj,
            .width = rect.w,
            .height = rect.h,
            .scale = 1,
        };
        const position = world_matrices.transformOf(&self.session.world, entity).position;
        const point = view.project(position) orelse return self.fail("{s} is outside the picture", .{name});
        return .{ .x = rect.x + point.x, .y = rect.y + point.y };
    }

    /// **A point over empty ground** — no entity under it, so a drop there
    /// SPAWNS rather than attaching.
    ///
    /// Found by asking the pane itself: `dropHover` names the entity under the
    /// pointer when the kind attaches to one, so a hint with no name in it is a
    /// point with nothing under it. Sweeping for that is how the gate stays
    /// independent of where the template happens to put its cube.
    fn emptyPoint(self: *Gate, texture_source: []const u8) !Point {
        const rect = self.preview.content_rect orelse return self.fail("the preview never reported a rect", .{});
        for ([_]f32{ 0.18, 0.82, 0.28, 0.72, 0.4, 0.6 }) |across| {
            for ([_]f32{ 0.78, 0.86, 0.7 }) |down| {
                const candidate: Point = .{ .x = rect.x + rect.w * across, .y = rect.y + rect.h * down };
                self.preview.dropHover(&.{texture_source}, candidate);
                try self.settle(1);
                // "Drop to texture X" is the sentence for a point WITH an
                // entity under it, whatever the projection; anything else is
                // free ground.
                if (!std.mem.startsWith(u8, self.preview.dropHintText(), "Drop to texture ")) {
                    self.preview.dropHover(&.{}, null);
                    try self.settle(1);
                    return candidate;
                }
            }
        }
        return self.fail("every point in the picture has an entity under it", .{});
    }

    fn sceneBytes(self: *Gate) ![]u8 {
        return self.session.project.readFile(allocator, "scenes/main.json", 4 * 1024 * 1024);
    }

    fn entityNamed(self: *Gate, name: []const u8) ?Entity {
        var iterator = self.session.world.entityIterator();
        while (iterator.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        return null;
    }

    /// Every commit subject, newest first (caller frees with `freeLines`).
    fn subjects(self: *Gate) ![][]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.appendSlice(allocator, &.{ "git", "log", "--format=%s" });
        const run = try std.process.run(allocator, blocking_io.io(), .{
            .argv = argv.items,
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
};

fn freeLines(lines: [][]u8) void {
    for (lines) |line| allocator.free(line);
    allocator.free(lines);
}

/// **A tagged widget from the LAST drawn frame.**
///
/// ⚠ Not `dvui.tagGet`: that reads `currentWindow()`, which panics outside
/// `Window.begin`/`end` — and a gate step asks its questions BETWEEN frames.
/// The window's own tag map survives the frame that filled it, so the question
/// is asked of the window directly.
fn tagged(gate: *Gate, name: []const u8) ?dvui.TagData {
    return gate.harness.window().tags.get(name);
}

/// Find a tagged widget's centre in the last drawn frame.
fn tagCentre(gate: *Gate, name: []const u8) !Point {
    const found = tagged(gate, name) orelse return gate.fail("no widget tagged \"{s}\" on screen", .{name});
    if (!found.visible) return gate.fail("the widget tagged \"{s}\" is not visible", .{name});
    return found.rect.center();
}

// ─── The steps ──────────────────────────────────────────────────────────────

fn step(gate: *Gate, which: Step) void {
    gate.current = which;
    gate.outcome.steps[which.index()].ran = true;
}

fn passed(gate: *Gate, which: Step) void {
    gate.outcome.steps[which.index()].ok = true;
}

/// **A drag over the picture says what will happen.** The hairline turns accent
/// and the pill spells the sentence — for the file being dragged when the
/// platform names it, and the invitation when it does not.
fn hoverSaysWhatWillHappen(gate: *Gate, model_source: []const u8) !void {
    step(gate, .hover_says_what_will_happen);
    const where = try gate.pictureCentre();

    // Nothing hovering: no pill.
    gate.preview.dropHover(&.{}, null);
    try gate.settle(2);
    if (tagged(gate, preview_pane_mod.drop_pill_tag) != null) {
        return gate.fail("the drop pill is on screen with nothing hovering", .{});
    }

    // A GLB hovering over the picture: the sentence names what it will do.
    gate.preview.dropHover(&.{model_source}, where);
    try gate.settle(2);
    const hint = gate.preview.dropHintText();
    if (!std.mem.eql(u8, hint, "Drop to add a model on the surface")) {
        return gate.fail("the pill says \"{s}\"", .{hint});
    }
    if (tagged(gate, preview_pane_mod.drop_pill_tag) == null) {
        return gate.fail("the pill was not drawn while a file hovered", .{});
    }
    if (!gate.preview.drop_ok) return gate.fail("a GLB was refused by the hover", .{});

    // A file the engine cannot read is refused, and says what it does read.
    gate.preview.dropHover(&.{"C:/desktop/notes.txt"}, where);
    try gate.settle(1);
    if (gate.preview.drop_ok) return gate.fail("a .txt was accepted by the hover", .{});
    if (std.mem.indexOf(u8, gate.preview.dropHintText(), ".png") == null) {
        return gate.fail("the refusal does not name what the engine reads: \"{s}\"", .{gate.preview.dropHintText()});
    }

    // The drag leaves: the target goes away with it.
    gate.preview.dropHover(&.{model_source}, null);
    try gate.settle(2);
    if (tagged(gate, preview_pane_mod.drop_pill_tag) != null) {
        return gate.fail("the pill stayed after the drag left", .{});
    }
    passed(gate, .hover_says_what_will_happen);
}

/// **The PNG lands where it was dropped.** In this 3-D template that is a
/// textured plane (a `Sprite` is what a 2-D one gets — the last step).
fn dropThePng(gate: *Gate, source: []const u8, where: Point) !void {
    step(gate, .drop_the_png);
    gate.preview.dropHover(&.{source}, where);
    try gate.settle(2);
    gate.preview.dropFiles(&.{source}, where);
    try gate.settle(2);

    if (!gate.session.project.exists("assets/textures/tile.png")) {
        return gate.fail("assets/textures/tile.png is not in the project", .{});
    }
    const plane = gate.entityNamed("Tile") orelse return gate.fail("no entity called Tile; the strip says \"{s}\"", .{gate.preview.notice[0..gate.preview.notice_len]});
    const renderer = gate.session.world.getComponent(plane, components.MeshRenderer) orelse
        return gate.fail("Tile has no MeshRenderer", .{});
    if (!std.mem.eql(u8, renderer.getMaterial(), "assets/textures/tile.png")) {
        return gate.fail("Tile wears \"{s}\"", .{renderer.getMaterial()});
    }
    // …AT THE DROP POINT: the world point under the pointer, not the origin.
    const at = world_matrices.transformOf(&gate.session.world, plane).position;
    if (@abs(at[0]) < 0.001 and @abs(at[2]) < 0.001) {
        return gate.fail("Tile landed on the origin, not under the pointer", .{});
    }

    // **The other half of the rule**: over an ENTITY, the same picture becomes
    // that surface's texture rather than a new plane — and the pill says so
    // before the person lets go. Asserted through the hover, so nothing is
    // imported twice to prove it.
    const centre = try gate.entityPoint("Cube");
    gate.preview.dropHover(&.{source}, centre);
    try gate.settle(1);
    const over_entity = gate.preview.dropHintText();
    if (!std.mem.startsWith(u8, over_entity, "Drop to texture ")) {
        return gate.fail("over an entity the pill says \"{s}\"", .{over_entity});
    }
    gate.preview.dropHover(&.{}, null);
    try gate.settle(1);
    passed(gate, .drop_the_png);
}

/// **The model stands on the ground**, scaled from its own units, with its
/// texture.
fn dropTheGlb(gate: *Gate, source: []const u8, where: Point) !void {
    step(gate, .drop_the_glb);
    gate.preview.dropHover(&.{source}, where);
    try gate.settle(2);
    gate.preview.dropFiles(&.{source}, where);
    try gate.settle(2);

    const fox = gate.entityNamed("Fox") orelse return gate.fail("no entity called Fox", .{});
    const renderer = gate.session.world.getComponent(fox, components.MeshRenderer) orelse
        return gate.fail("Fox has no MeshRenderer", .{});
    if (!std.mem.eql(u8, renderer.getMesh(), "assets/models/fox.glb")) {
        return gate.fail("Fox's mesh is \"{s}\"", .{renderer.getMesh()});
    }
    const local = gate.session.world.getComponent(fox, Transform) orelse
        return gate.fail("Fox has no Transform", .{});
    // The Khronos Fox is authored in centimetres (~140 units across), so the
    // importer reads it as such and writes the scale into the FILE's sidecar
    // (every use of it is metres), leaving the entity at scale 1. Whatever it
    // decides, the model must STAND on the surface it was dropped on.
    const file_scale = @import("../assets/import_settings.zig").read(allocator, &gate.session.project, "assets/models/fox.glb").scale;
    if (file_scale != 0.01 or local.scale[1] != 1) {
        return gate.fail("Fox's file is scaled by {d} and the entity by {d}, not the sidecar's 0.01 and 1", .{ file_scale, local.scale[1] });
    }
    const at = world_matrices.transformOf(&gate.session.world, fox).position;
    if (at[1] < -0.001) return gate.fail("Fox sank to y = {d}", .{at[1]});
    // …and it is where the pointer was, not at the origin.
    if (@abs(at[0]) < 0.001 and @abs(at[2]) < 0.001) {
        return gate.fail("Fox landed on the origin, not under the pointer", .{});
    }
    // The status strip carries what the importer decided, which is the one
    // place a person is told about the unit ladder.
    const notice = gate.preview.notice[0..gate.preview.notice_len];
    if (std.mem.indexOf(u8, notice, "centimetres") == null) {
        return gate.fail("the strip says \"{s}\", not what unit was assumed", .{notice});
    }
    passed(gate, .drop_the_glb);
}

/// **The WAV becomes an `AudioSource`** at the drop point.
fn dropTheWav(gate: *Gate, source: []const u8, where: Point) !void {
    step(gate, .drop_the_wav);
    gate.preview.dropHover(&.{source}, where);
    try gate.settle(2);
    gate.preview.dropFiles(&.{source}, where);
    try gate.settle(2);

    const speaker = gate.entityNamed("Coin") orelse return gate.fail("no entity called Coin", .{});
    const source_component = gate.session.world.getComponent(speaker, components.AudioSource) orelse
        return gate.fail("Coin has no AudioSource", .{});
    if (!std.mem.eql(u8, source_component.getClip(), "assets/sounds/coin.wav")) {
        return gate.fail("Coin's clip is \"{s}\"", .{source_component.getClip()});
    }
    passed(gate, .drop_the_wav);
}

/// **"Play it on click"**, the clause an agent turn would answer: a three-line
/// script on the entity that just arrived, then a real click while the scene
/// plays — and the **event ring** says the sound was played. The event, not the
/// audio: a test machine has no device and the engine never opens one
/// (docs/AUDIO.md).
fn theSoundPlaysOnClick(gate: *Gate) !void {
    step(gate, .the_sound_plays_on_click);
    const speaker = gate.entityNamed("Coin") orelse return gate.fail("no entity called Coin", .{});
    try gate.session.project.writeFile("scripts/coin.lua", click_script);
    gate.session.ops().setComponent(.{
        .entity = speaker,
        .component = "Script",
        .fields_json = "{\"path\":\"scripts/coin.lua\"}",
    }) catch |err| return gate.fail("the script would not attach: {s}", .{@errorName(err)});

    try gate.session.ops().setPlayState(.playing);
    try gate.settle(2);
    const from_frame = gate.session.frame;
    try gate.session.ops().injectInput(.{ .kind = .mouse_button, .name = "Mouse1", .phase = .press });
    try gate.session.ops().step(4);

    const events = try gate.session.ops().events(allocator, .{ .kind = "script_event", .since_frame = from_frame });
    defer Session.freeEventRecords(allocator, events);
    var played = false;
    for (events) |event| {
        if (std.mem.indexOf(u8, event.detail_json, "coin:played") != null) played = true;
    }
    try gate.session.ops().setPlayState(.stopped);
    try gate.settle(2);
    if (!played) return gate.fail("{d} script event(s) after the click, none of them the clip's", .{events.len});
    passed(gate, .the_sound_plays_on_click);
}

/// **`/assets` shows three files with one user each.**
fn theAssetsSheetListsThree(gate: *Gate) !void {
    step(gate, .the_assets_sheet_lists_three);
    // The scene has to be on disk for the where-used scan to see it; the last
    // import's checkpoint saved it, and the play round trip above did not.
    gate.preview.openAssets("");
    try gate.settle(3);
    if (tagged(gate, assets_sheet_mod.sheet_tag) == null) {
        return gate.fail("the /assets sheet did not draw", .{});
    }

    const rows = gate.preview.assets.visible();
    var seen: usize = 0;
    for (rows) |*row| {
        const ours = std.mem.eql(u8, row.path(), "assets/textures/tile.png") or
            std.mem.eql(u8, row.path(), "assets/models/fox.glb") or
            std.mem.eql(u8, row.path(), "assets/sounds/coin.wav");
        if (!ours) continue;
        seen += 1;
        // One user each — the scene that shows them — **except the clip**, which
        // the "play it on click" script names as well. A Lua script that
        // mentions a path counts as a user on purpose (docs/ASSETS.md →
        // "Where-used"): it is what stops `zigame asset rm` from deleting a
        // sound the game plays.
        const wanted: u32 = if (std.mem.eql(u8, row.path(), "assets/sounds/coin.wav")) 2 else 1;
        if (row.used_by != wanted) {
            return gate.fail("{s} is used by {d}, not {d}", .{ row.path(), row.used_by, wanted });
        }
        if (row.bytes == 0) return gate.fail("{s} has no size", .{row.path()});
    }
    if (seen != 3) return gate.fail("the sheet lists {d} of the three dropped files", .{seen});

    // The filter is a real field, and "unused" is the question the Delete
    // button asks: every dropped file has a user, so it shows nothing.
    const filtered = assets_sheet_mod.visibleCount(rows, "unused");
    if (filtered != assets_sheet_mod.unusedCount(rows)) {
        return gate.fail("the unused filter and the unused count disagree", .{});
    }
    passed(gate, .the_assets_sheet_lists_three);
}

/// **A row selects the asset's users**, and the sheet closes.
fn theSheetSelectsTheUsers(gate: *Gate) !void {
    step(gate, .the_sheet_selects_the_users);
    // Cursor onto the model's row, then Enter — the keyboard route, which is
    // the one a person who filtered uses.
    var index: usize = 0;
    var found: ?usize = null;
    for (gate.preview.assets.visible()) |*row| {
        if (std.mem.eql(u8, row.path(), "assets/models/fox.glb")) found = index;
        index += 1;
    }
    const target = found orelse return gate.fail("the model is not in the sheet", .{});
    gate.preview.assets.cursor = 0;
    for (0..target) |_| {
        try gate.harness.open();
        try gate.harness.pressKey(.down);
        gate.draw();
        try gate.harness.close();
    }
    try gate.settle(1);
    try gate.harness.open();
    try gate.harness.pressKey(.enter);
    gate.draw();
    try gate.harness.close();
    try gate.settle(2);

    if (gate.preview.assets.open) return gate.fail("the sheet stayed open after a row was taken", .{});
    const fox = gate.entityNamed("Fox") orelse return gate.fail("no entity called Fox", .{});
    const selection = &gate.preview.drawer.state.selection;
    if (!selection.isSelected(fox)) {
        return gate.fail("{d} selected, and Fox is not one of them", .{selection.count()});
    }
    passed(gate, .the_sheet_selects_the_users);
}

/// **The drawer's Import-settings card writes one key**, and the file on disk
/// holds only that key.
fn theSidecarCardWritesOneKey(gate: *Gate) !void {
    step(gate, .the_sidecar_card_writes_one_key);
    const plane = gate.entityNamed("Tile") orelse return gate.fail("no entity called Tile; the strip says \"{s}\"", .{gate.preview.notice[0..gate.preview.notice_len]});
    gate.preview.drawer.state.selectAndOpen(plane);
    // The drawer slides; give it time to be all the way out.
    for (0..60) |_| try gate.frame();

    // No sidecar yet: nothing about this file differs from a default.
    if (gate.session.project.exists("assets/textures/tile.png.import.json")) {
        return gate.fail("a sidecar exists before anything was changed", .{});
    }

    // The card is drawn for the picture the plane wears, and its rows are the
    // texture's keys.
    const asset = import_card.assetOf(&gate.session.world, plane) orelse
        return gate.fail("the card found no asset on Tile", .{});
    if (!std.mem.eql(u8, asset.path, "assets/textures/tile.png")) {
        return gate.fail("the card is showing \"{s}\"", .{asset.path});
    }

    // Turn mipmaps off through the real checkbox: find it by walking the
    // drawer's rows for the one row the card draws with that label.
    const before = import_settings.read(allocator, &gate.session.project, asset.path);
    if (!before.mipmaps) return gate.fail("mipmaps were already off", .{});
    if (std.c.getenv("ZIGAME_GATE9_DUMP") != null) try dumpDrawer(gate);
    const checkbox = try findMipmapsCheckbox(gate);
    try gate.clickAt(checkbox.x, checkbox.y);
    try gate.quiesce();

    const after = import_settings.read(allocator, &gate.session.project, asset.path);
    if (after.mipmaps) return gate.fail("the checkbox at {d:.0},{d:.0} did not turn mipmaps off; strip \"{s}\"", .{
        checkbox.x,
        checkbox.y,
        gate.preview.notice[0..gate.preview.notice_len],
    });

    // **The file holds only the key that changed.** That is the whole sidecar
    // rule: sparse, and deleted when nothing differs.
    const bytes = gate.session.project.readFile(allocator, "assets/textures/tile.png.import.json", 4096) catch
        return gate.fail("no sidecar was written", .{});
    defer allocator.free(bytes);
    if (std.mem.indexOf(u8, bytes, "mipmaps") == null) {
        return gate.fail("the sidecar does not mention mipmaps: {s}", .{bytes});
    }
    for ([_][]const u8{ "filter", "color_space", "sprite_sheet", "scale", "up_axis" }) |key| {
        if (std.mem.indexOf(u8, bytes, key) != null) {
            return gate.fail("the sidecar also holds \"{s}\", which nobody changed", .{key});
        }
    }

    // …and it is one `edit:` checkpoint, captioned after the FILE.
    const lines = try gate.subjects();
    defer freeLines(lines);
    if (lines.len == 0) return gate.fail("the project has no history", .{});
    if (std.mem.indexOf(u8, lines[0], "tile.png") == null or
        std.mem.indexOf(u8, lines[0], "mipmaps") == null)
    {
        return gate.fail("HEAD is \"{s}\", not the sidecar edit", .{lines[0]});
    }
    passed(gate, .the_sidecar_card_writes_one_key);
}

/// Print the frame's widget tree — a probe for "where did that row actually
/// go", armed with `ZIGAME_GATE9_DUMP=1`.
fn dumpDrawer(gate: *Gate) !void {
    var buffer: [512 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try gate.harness.dumpUi(gate, &writer, .tree);
    std.debug.print("{s}\n", .{writer.buffered()});
}

/// How much of the drawer's bottom belongs to its footer (the add-component
/// dropdown and Delete entity, plus their padding): a row scrolled under that
/// is on screen and unreachable.
const drawer_footer_height: f32 = 64;

/// The Mipmaps checkbox in the open drawer, by its row's tag — never by
/// sweeping the panel for a click that changes something, which is a test that
/// passes for the wrong reason the day another checkbox lands above it.
///
/// The Import-settings card is the LAST card in the property panel, so it is
/// usually below the fold: the drawer is scrolled until the row is on screen,
/// with the wheel, over the panel, exactly as a person would.
fn findMipmapsCheckbox(gate: *Gate) !Point {
    const tag = comptime import_card.rowTag(.mipmaps);
    const rect = gate.preview.content_rect orelse return gate.fail("no picture", .{});
    // Over the PROPERTY panel, which is the drawer's lower half: the upper half
    // is the scene tree, and a wheel there scrolls the wrong list.
    const over: Point = .{
        .x = rect.x + rect.w - inspect_drawer.width * 0.5,
        .y = rect.y + rect.h * 0.72,
    };
    for (0..60) |_| {
        if (tagged(gate, tag)) |found| {
            // Geometry, not dvui's `visible` flag: a row inside a scroll
            // container reports `visible = false` while the container is still
            // deciding what it shows, and the question here is only "can the
            // mouse reach it".
            // Clear of the drawer's FOOTER (the add-component dropdown and
            // Delete entity), which is drawn over the bottom of the panel: a
            // row that has scrolled behind it is on screen and unclickable.
            const floor = rect.y + rect.h - drawer_footer_height;
            if (found.rect.y > rect.y and found.rect.y + found.rect.h < floor) {
                // ⚠ **Let the scroll SETTLE before taking the coordinate.**
                // dvui animates a wheel scroll over several frames, so the rect
                // read on the frame the row first appears is not where the row
                // will be when the click lands — the press then falls on the
                // row above it and nothing happens (an hour, 2026-09-05).
                var previous = found.rect;
                for (0..30) |_| {
                    try gate.settle(2);
                    const now = tagged(gate, tag) orelse break;
                    if (@abs(now.rect.y - previous.y) < 0.01) {
                        // The LEFT of the value cell: the wrapper fills the
                        // value column and the checkbox sits at its start, so
                        // the cell's centre is empty space beside it.
                        return .{ .x = now.rect.x + now.rect.h / 2, .y = now.rect.y + now.rect.h / 2 };
                    }
                    previous = now.rect;
                }
                return gate.fail("the drawer's scroll never settled", .{});
            }
        }
        try gate.harness.open();
        try gate.harness.moveTo(over.x, over.y);
        try gate.harness.wheel(-3);
        gate.draw();
        try gate.harness.close();
        try gate.settle(1);
    }
    const found = tagged(gate, tag);
    return gate.fail("the Mipmaps row never came into view (tag {any}, reveal {d:.2}, picture {d:.0}x{d:.0})", .{
        if (found) |value| value.rect else null,
        gate.preview.drawer.reveal,
        rect.w,
        rect.h,
    });
}

/// **The project folder holds only plain files.**
fn plainFilesOnly(gate: *Gate) !void {
    step(gate, .plain_files_only);
    const scene = try gate.sceneBytes();
    defer allocator.free(scene);
    for ([_][]const u8{ "assets/models/fox.glb", "assets/textures/tile.png", "assets/sounds/coin.wav" }) |path| {
        if (std.mem.indexOf(u8, scene, path) == null) {
            return gate.fail("the scene file does not name {s}", .{path});
        }
    }
    // The sidecar is JSON a person can read, and the assets are where the doc
    // says they are.
    const sidecar = try gate.session.project.readFile(allocator, "assets/textures/tile.png.import.json", 4096);
    defer allocator.free(sidecar);
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, sidecar, .{}) catch
        return gate.fail("the sidecar is not JSON: {s}", .{sidecar});
    parsed.deinit();
    passed(gate, .plain_files_only);
}

/// **The agent's next `list_entities` sees all three.**
fn listEntitiesSeesAllThree(gate: *Gate) !void {
    step(gate, .list_entities_sees_all_three);
    const listed = try gate.session.ops().listEntities(allocator);
    defer Session.freeEntitySummaries(allocator, listed);
    var seen_plane = false;
    var seen_fox = false;
    var seen_speaker = false;
    for (listed) |summary| {
        if (std.mem.eql(u8, summary.name, "Tile")) seen_plane = true;
        if (std.mem.eql(u8, summary.name, "Fox")) seen_fox = true;
        if (std.mem.eql(u8, summary.name, "Coin")) seen_speaker = true;
    }
    if (!(seen_plane and seen_fox and seen_speaker)) {
        return gate.fail("list_entities sees Tile={}, Fox={}, Coin={}", .{ seen_plane, seen_fox, seen_speaker });
    }
    passed(gate, .list_entities_sees_all_three);
}

/// **One `edit:` checkpoint per drop**, made by the op and captioned by it.
fn threeEditCheckpoints(gate: *Gate) !void {
    step(gate, .three_edit_checkpoints);
    const lines = try gate.subjects();
    defer freeLines(lines);
    var imports: usize = 0;
    for (lines) |line| {
        if (std.mem.indexOf(u8, line, "Imported ") != null) imports += 1;
    }
    if (imports != 3) {
        for (lines) |line| std.debug.print("  history: {s}\n", .{line});
        return gate.fail("{d} import checkpoints, not 3", .{imports});
    }
    // …and every one of them carries the `edit:` prefix a direct edit gets.
    var prefixed: usize = 0;
    for (lines) |line| {
        if (std.mem.startsWith(u8, line, preview_pane_mod.direct_edit_prefix) and
            std.mem.indexOf(u8, line, "Imported ") != null) prefixed += 1;
    }
    if (prefixed != 3) return gate.fail("{d} of the 3 imports are `edit:` checkpoints", .{prefixed});
    passed(gate, .three_edit_checkpoints);
}

/// **In a 2-D scene a picture is a `Sprite`, at the drop point.** The same
/// gesture, over a scene whose camera is orthographic — which is what the
/// importer reads to decide (`Session.hasOrthographicCamera`).
fn aSpriteInA2dScene(gate: *Gate, texture_source: []const u8, where: Point) !void {
    step(gate, .a_sprite_in_a_2d_scene);
    // Make the scene's own camera orthographic, which is all "this is a 2-D
    // project" means to the importer.
    var camera: ?Entity = null;
    var iterator = gate.session.world.entityIterator();
    while (iterator.next()) |entity| {
        if (gate.session.world.hasComponent(entity, components.CameraComponent)) camera = entity;
    }
    const eye = camera orelse return gate.fail("the template has no camera", .{});
    try gate.session.ops().setComponent(.{
        .entity = eye,
        .component = "Camera",
        .fields_json = "{\"mode\":\"orthographic\"}",
    });
    try gate.settle(2);

    // A second copy of the same picture under another name, so the import is
    // not deduplicated into the plane that is already there.
    const badge_bytes = try badgePng();
    defer allocator.free(badge_bytes);
    const second = try gate.onDesktop("badge.png", badge_bytes);
    defer allocator.free(second);
    _ = texture_source;

    gate.preview.dropHover(&.{second}, where);
    try gate.settle(2);
    const hint = gate.preview.dropHintText();
    if (!std.mem.eql(u8, hint, "Drop to add a sprite")) {
        return gate.fail("the 2-D pill says \"{s}\"", .{hint});
    }
    gate.preview.dropFiles(&.{second}, where);
    try gate.settle(2);

    const badge = gate.entityNamed("Badge") orelse return gate.fail("no entity called Badge", .{});
    const sprite = gate.session.world.getComponent(badge, components.Sprite) orelse
        return gate.fail("Badge has no Sprite", .{});
    if (!std.mem.eql(u8, sprite.getTexture(), "assets/textures/badge.png")) {
        return gate.fail("the Sprite shows \"{s}\"", .{sprite.getTexture()});
    }
    const at = world_matrices.transformOf(&gate.session.world, badge).position;
    if (@abs(at[0]) < 0.001 and @abs(at[1]) < 0.001) {
        return gate.fail("the sprite landed on the origin, not under the pointer", .{});
    }
    passed(gate, .a_sprite_in_a_2d_scene);
}

/// A 32×32 checkerboard: big enough to have a mip chain, small enough to be
/// free, and NOT a sheet (no transparent gutters), so no sidecar is written on
/// import and the card's own edit is the only thing in the file.
fn texturePng() ![]u8 {
    return fixtures.checkerPng(allocator, 4, 8, .{ 235, 235, 235, 255 }, .{ 30, 30, 34, 255 });
}

/// A second picture with DIFFERENT bytes, so the 2-D step imports a new file
/// instead of being deduplicated onto the first one.
fn badgePng() ![]u8 {
    return fixtures.checkerPng(allocator, 2, 8, .{ 250, 80, 40, 255 }, .{ 20, 20, 24, 255 });
}

// ─── The run ────────────────────────────────────────────────────────────────

fn runTheGate(gate: *Gate) !void {
    const texture = try texturePng();
    defer allocator.free(texture);
    const texture_source = try gate.onDesktop("tile.png", texture);
    defer allocator.free(texture_source);
    const model_source = try gate.onDesktop("fox.glb", fox_glb);
    defer allocator.free(model_source);
    const sound_source = try gate.onDesktop("coin.wav", wav_bytes);
    defer allocator.free(sound_source);

    // Two settling frames before anything is aimed: dvui's layout is two-pass,
    // so the picture has no rect until the second one.
    try gate.settle(4);

    try hoverSaysWhatWillHappen(gate, model_source);
    // One point over empty ground, so every drop SPAWNS rather than attaching:
    // "where it was dropped" is the claim, and a point over the template's cube
    // would test the other half of the rule (see the end of `dropThePng`).
    // A FRESH empty point before each drop: the file dropped a moment ago is
    // now an entity, and dropping the next one on top of it would attach rather
    // than spawn (which is the rule, and is asserted at the end of the PNG
    // step).
    try dropThePng(gate, texture_source, try gate.emptyPoint(texture_source));
    try dropTheGlb(gate, model_source, try gate.emptyPoint(texture_source));
    try dropTheWav(gate, sound_source, try gate.emptyPoint(texture_source));
    try theSoundPlaysOnClick(gate);
    try theAssetsSheetListsThree(gate);
    try theSheetSelectsTheUsers(gate);
    try theSidecarCardWritesOneKey(gate);
    try plainFilesOnly(gate);
    try listEntitiesSeesAllThree(gate);
    try threeEditCheckpoints(gate);
    try aSpriteInA2dScene(gate, texture_source, try gate.emptyPoint(texture_source));

    const scene = try gate.sceneBytes();
    defer allocator.free(scene);
    const length = @min(scene.len, gate.outcome.scene.len);
    @memcpy(gate.outcome.scene[0..length], scene[0..length]);
    gate.outcome.scene_len = length;
}

/// Perform the whole scenario once on a fresh project.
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

// ─── One run, shared by every per-step test ─────────────────────────────────

var shared_outcome: RunOutcome = .{};
var shared_ran = false;

fn sharedRun() *const RunOutcome {
    if (!shared_ran) {
        shared_ran = true;
        performRun(&shared_outcome);
    }
    return &shared_outcome;
}

/// One per-step assertion, reading the shared run.
fn expectStep(which: Step) !void {
    const outcome = sharedRun();
    if (outcome.skipped) return error.SkipZigTest;
    const result = outcome.result(which);
    if (result.ok) return;
    if (!result.ran) {
        std.debug.print("gate9 step \"{s}\" never ran (an earlier step failed)\n", .{@tagName(which)});
        return error.GateStepDidNotRun;
    }
    std.debug.print("gate9 step \"{s}\": {s}\n", .{ @tagName(which), result.reason() });
    return error.GateStepFailed;
}

// ─── The tests ──────────────────────────────────────────────────────────────

test "the Phase 9 gate: three files dropped on the preview, the sheet, the sidecar card" {
    const outcome = sharedRun();
    if (outcome.skipped) return error.SkipZigTest;
    if (outcome.failure) |err| {
        for (outcome.steps, 0..) |result, index| {
            if (!result.ran) continue;
            std.debug.print("gate9 {d} {s}: {s}\n", .{
                index,
                if (result.ok) "ok  " else "FAIL",
                if (result.ok) "" else result.reason(),
            });
        }
        return err;
    }
    try expect(outcome.scene_len > 0);
}

test "gate 9 step 1: a hovering file says what it will do" {
    try expectStep(.hover_says_what_will_happen);
}

test "gate 9 step 2: the PNG lands where it was dropped" {
    try expectStep(.drop_the_png);
}

test "gate 9 step 3: the model stands on the surface, scaled from its own units" {
    try expectStep(.drop_the_glb);
}

test "gate 9 step 4: the WAV becomes an AudioSource" {
    try expectStep(.drop_the_wav);
}

test "gate 9 step 5: the sound plays on a click, and the event ring says so" {
    try expectStep(.the_sound_plays_on_click);
}

test "gate 9 step 6: /assets lists the three files with one user each" {
    try expectStep(.the_assets_sheet_lists_three);
}

test "gate 9 step 7: a row selects the asset's users and closes the sheet" {
    try expectStep(.the_sheet_selects_the_users);
}

test "gate 9 step 8: the sidecar card writes exactly the key it changed" {
    try expectStep(.the_sidecar_card_writes_one_key);
}

test "gate 9 step 9: the project folder holds only plain files" {
    try expectStep(.plain_files_only);
}

test "gate 9 step 10: list_entities sees all three" {
    try expectStep(.list_entities_sees_all_three);
}

test "gate 9 step 11: three `edit:` checkpoints, one per drop" {
    try expectStep(.three_edit_checkpoints);
}

test "gate 9 step 12: a picture dropped in a 2-D scene is a Sprite" {
    try expectStep(.a_sprite_in_a_2d_scene);
}

test "the gate is deterministic: three runs write the same scene" {
    const first = sharedRun();
    if (first.skipped) return error.SkipZigTest;
    if (first.failure) |err| return err;

    for (0..2) |run| {
        var outcome: RunOutcome = .{};
        performRun(&outcome);
        if (outcome.skipped) return error.SkipZigTest;
        if (outcome.failure) |err| {
            std.debug.print("gate9 determinism run {d} failed\n", .{run + 2});
            return err;
        }
        if (!std.mem.eql(u8, first.sceneBytes(), outcome.sceneBytes())) {
            std.debug.print("gate9 run {d} wrote a different scene than the first\n", .{run + 2});
            return error.SceneNotDeterministic;
        }
    }
}
