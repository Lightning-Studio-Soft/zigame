//! **The sheets the preview opens**: `/assets`, `/input`, `/settings`, the prefabs sheet
//! and its drag-out, `/scenes` and the scene and screen files it opens, `/publish`, the
//! camera bookmarks and the `F1` shortcut sheet.
//!
//! Methods of `PreviewPane`, re-declared on it (`preview_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const Session = @import("../ops/ops.zig").Session;
const shortcuts = @import("shortcuts.zig");
const camera_sheet_mod = @import("camera_sheet.zig");
const prefabs_sheet_mod = @import("prefabs_sheet.zig");
const prefab_mod = @import("../scene/prefab.zig");
const input_sheet_mod = @import("input_sheet.zig");
const settings_sheet_mod = @import("settings_sheet.zig");
const features_sheet_mod = @import("features_sheet.zig");
const feature_door = @import("feature_door.zig");
const scenes_sheet_mod = @import("scenes_sheet.zig");
const publish_sheet_mod = @import("publish_sheet.zig");
const math = @import("../math/vec.zig");
const context_mod = @import("context.zig");
const notice_bytes: usize = context_mod.DirectEdits.caption_bytes;
const version_caption = @import("../version.zig").caption;
const preview_pane = @import("preview_pane.zig");
const PreviewPane = preview_pane.PreviewPane;
const shortcut_sheet_width = preview_pane.shortcut_sheet_width;
const shortcut_key_width = preview_pane.shortcut_key_width;
const shortcut_scrollbar_width = preview_pane.shortcut_scrollbar_width;
const shortcut_sheet_tag = preview_pane.shortcut_sheet_tag;
const shortcut_tour_tag = preview_pane.shortcut_tour_tag;
const shortcut_features_tag = preview_pane.shortcut_features_tag;
const shortcut_first_key_tag = preview_pane.shortcut_first_key_tag;
const shortcut_search_tag = preview_pane.shortcut_search_tag;
const shortcut_search_clear_tag = preview_pane.shortcut_search_clear_tag;
const search_field = @import("search_field.zig");
const version_caption_tag = preview_pane.version_caption_tag;
const sheetRect = preview_pane.sheetRect;
const fittedSheetRect = preview_pane.fittedSheetRect;
const entityNamesAsset = preview_pane.entityNamesAsset;

/// **Open the `/assets` sheet** — the chat's `/assets` command and the F1
/// row both land here.
pub fn openAssets(self: *PreviewPane, filter: []const u8) void {
    self.closeSheets();
    self.assets.show(self.scene.session, self.allocator, filter);
    self.still_revision +%= 1;
}

/// **One transient sheet at a time.** They all centre on the same free area
/// and all draw glass, so a second one opens ON TOP of the first and the
/// one underneath shows around its edges — `/settings` over `/input` read
/// as a rendering fault rather than as two panels (live drive at 175 %,
/// 2026-09-06). Opening one closes the others; Esc and each sheet's own `×`
/// still close whatever is up. One that was put away keeps what it holds.
pub fn closeSheets(self: *PreviewPane) void {
    if (self.scenes_sheet.open) self.scenes_sheet.renaming = null;
    if (self.camera_sheet.open) self.camera_sheet.renaming = null;
    if (self.publish_sheet.open) self.publish_sheet.close();
    if (self.merge_sheet.isOpen()) self.merge_sheet.close();
    self.settings_sheet.closed();
    for (std.enums.values(Sheet)) |sheet| sheet.flag(self).* = false;
    self.input.listening = null;
}

/// What `putAway` took off the screen.
pub const PutAway = struct {
    sheet: ?Sheet = null,
    /// The merge sheet, over the copies.
    merge: bool = false,
    /// The words the key bindings were searched for: that sheet and Settings show
    /// the same ones, and opening either shows them all.
    key_filter: ?[input_sheet_mod.filter_bytes]u8 = null,
};

/// **The sheet that is up, put away for a moment** (the tour shows another
/// place): off the screen with all that was typed and chosen there, for
/// `bringBack`. Closing one forgets it: a name half typed, the files that were
/// just built, the parts of a merge.
pub fn putAway(self: *PreviewPane) PutAway {
    const away: PutAway = .{ .sheet = openedSheet(self), .merge = self.merge_sheet.isOpen(), .key_filter = self.input.filter };
    if (away.sheet) |sheet| sheet.flag(self).* = false;
    if (away.merge) self.merge_sheet.away = true;
    // A key that is pressed now is not the one it waited for.
    self.input.listening = null;
    return away;
}

/// **Back again, as it was**, in place of whatever is up now.
pub fn bringBack(self: *PreviewPane, away: PutAway) void {
    if (away.sheet == null and !away.merge) return;
    self.closeSheets();
    if (away.key_filter) |words| self.input.filter = words;
    if (away.sheet) |sheet| sheet.flag(self).* = true;
    if (away.merge) self.merge_sheet.away = false;
    self.still_revision +%= 1;
}

/// **The shortcuts sheet opened, or closed when it is up**: `F1`, and the help
/// button's menu.
pub fn toggleShortcuts(self: *PreviewPane) void {
    const opening = !self.show_shortcuts;
    self.closeSheets();
    self.show_shortcuts = opening;
    if (opening) self.shortcut_search.reset();
}

/// **The snapshots sheet opened, or closed when it is up**: the tool bar's
/// folder and its row in the "..." menu.
pub fn toggleSnapshots(self: *PreviewPane) void {
    const opening = !self.show_snapshots;
    self.closeSheets();
    self.show_snapshots = opening;
    if (!opening) return;
    self.snapshot_search.reset();
    self.refreshSnapshotList();
}

/// The tag of the frosted scrim under whichever sheet is up.
pub const scrim_tag = "sheet-scrim";

/// **Every sheet over the picture**, by the name `PreviewPane.drawPanels` shows
/// it under (`motion.present`). A sheet that is not here has no scrim:
/// `sheet_blur_scan_tests.zig` reads that function for one, and
/// `sheet_blur_tests.zig` opens each of these to see that what it covers is
/// blurred.
pub const Sheet = enum {
    shortcuts,
    snapshots,
    assets,
    input,
    settings,
    theme,
    style,
    camera,
    prefabs,
    sound,
    @"state-graph",
    screens,
    scenes,
    publish,
    upgrade,
    features,

    pub fn isOpen(self: Sheet, pane: *const PreviewPane) bool {
        return self.flag(pane).*;
    }

    /// Whether it is up, where the pane keeps it.
    fn flag(self: Sheet, pane: anytype) @TypeOf(&pane.show_shortcuts) {
        return switch (self) {
            .shortcuts => &pane.show_shortcuts,
            .snapshots => &pane.show_snapshots,
            .assets => &pane.assets.open,
            .input => &pane.input.open,
            .settings => &pane.settings_sheet.open,
            .theme => &pane.theme_sheet.open,
            .style => &pane.style_sheet.open,
            .camera => &pane.camera_sheet.open,
            .prefabs => &pane.prefabs_sheet.open,
            .sound => &pane.sound_sheet.open,
            .@"state-graph" => &pane.state_graph_sheet.open,
            .screens => &pane.screens_sheet.open,
            .scenes => &pane.scenes_sheet.open,
            .publish => &pane.publish_sheet.open,
            .upgrade => &pane.upgrade_card.open,
            .features => &pane.features_sheet.open,
        };
    }
};

/// **Whether a sheet is up over the picture**: what the scrim under the sheets
/// fades toward (`PreviewPane.drawPanels`).
pub fn sheetOpen(self: *const PreviewPane) bool {
    return openedSheet(self) != null;
}

/// The sheet that is up, or null.
pub fn openedSheet(self: *const PreviewPane) ?Sheet {
    for (std.enums.values(Sheet)) |sheet| {
        if (sheet.isOpen(self)) return sheet;
    }
    return null;
}

/// **Open a sheet by its name**, as its own command or button does.
pub fn openSheet(self: *PreviewPane, sheet: Sheet) void {
    switch (sheet) {
        .shortcuts => if (!self.show_shortcuts) self.toggleShortcuts(),
        .snapshots => if (!self.show_snapshots) self.toggleSnapshots(),
        .assets => self.openAssets(""),
        .input => self.openInput(""),
        .settings => self.openSettings(),
        .theme => self.openTheme(),
        .style => self.openStyle(),
        .camera => self.openCamera(),
        .prefabs => self.openPrefabs(),
        .sound => self.openSounds(),
        .@"state-graph" => self.openStateGraph(null),
        .screens => self.openScreens(),
        .scenes => self.openScenes(),
        .publish => self.openPublish(),
        .upgrade => self.openUpgrade(),
        .features => self.openFeatures(""),
    }
}

/// **Open the `/input` sheet** — the chat's `/input` command and the F1
/// row both land here.
pub fn openInput(self: *PreviewPane, filter: []const u8) void {
    self.closeSheets();
    self.input.show(self.scene.session, self.allocator, filter);
    self.still_revision +%= 1;
}

/// **Open the `/settings` sheet.**
pub fn openSettings(self: *PreviewPane) void {
    self.closeSheets();
    self.input.show(self.scene.session, self.allocator, "");
    self.input.open = false;
    self.settings_sheet.show(self.scene.session, self.allocator);
    self.still_revision +%= 1;
}

/// **Settings opened, or closed when it is up**: the title bar's gear and
/// `Ctrl+,`.
pub fn toggleSettings(self: *PreviewPane) void {
    if (!self.settings_sheet.open) return self.openSettings();
    closeSettings(self);
    self.still_revision +%= 1;
}

fn closeSettings(self: *PreviewPane) void {
    self.settings_sheet.closed();
    self.settings_sheet.open = false;
    self.input.listening = null;
}

/// **Open Settings on Permissions** — the chat's `/permissions`.
pub fn openPermissions(self: *PreviewPane) void {
    self.openSettings();
    self.settings_sheet.go(.permissions, self.scene.session, self.allocator);
}

/// **Open Settings on one page.** When it is up already it only turns the page,
/// and a change typed there and not applied yet stays.
pub fn openSettingsAt(self: *PreviewPane, page: settings_sheet_mod.Page) void {
    if (!self.settings_sheet.open) self.openSettings();
    if (self.settings_sheet.page != page) self.settings_sheet.go(page, self.scene.session, self.allocator);
}

pub fn openTheme(self: *PreviewPane) void {
    self.closeSheets();
    self.theme_sheet.show(self.scene.session);
    self.still_revision +%= 1;
}

/// **Open the `/style` sheet** — the chat's bare `/style`.
pub fn openStyle(self: *PreviewPane) void {
    self.closeSheets();
    self.style_sheet.show(self.scene.session);
    self.still_revision +%= 1;
}

/// **Open the `/camera` sheet** — the chat's `/camera` command and the F1
/// row land here.
pub fn openCamera(self: *PreviewPane) void {
    self.closeSheets();
    self.camera_sheet.show(self.scene.session, self.allocator);
    self.still_revision +%= 1;
}

/// **Open the `/prefabs` sheet** — the chat's `/prefabs` command lands here.
pub fn openPrefabs(self: *PreviewPane) void {
    self.closeSheets();
    self.prefabs_sheet.show(self.scene.session, self.allocator);
    self.still_revision +%= 1;
}

/// **Open the `/sounds` sheet**: the sound designer (docs/AUDIO.md →
/// "Making sounds and music").
pub fn openSounds(self: *PreviewPane) void {
    self.closeSheets();
    self.sound_sheet.show();
    self.still_revision +%= 1;
}

/// **Open the state graph sheet** (`/graph`, the inspector's **Graph** button
/// on an `AnimationStates` row): `entity`'s machine, or the selection's
/// (docs/EDITOR.md → "The state graph").
pub fn openStateGraph(self: *PreviewPane, entity: ?@import("../ops/api.zig").Entity) void {
    self.closeSheets();
    self.state_graph_sheet.show(entity);
    self.still_revision +%= 1;
}

/// The `/prefabs` sheet, and what it asked for.
pub fn drawPrefabsSheet(self: *PreviewPane, free: dvui.Rect, scene: ds.GlassSceneHandle) void {
    const rect = fittedSheetRect(free, .{ .tag = prefabs_sheet_mod.sheet_tag, .list = prefabs_sheet_mod.list_tag, .width = prefabs_sheet_mod.sheet_width });
    const outcome = self.prefabs_sheet.draw(scene, rect, self.prefabSubject());
    self.showPrefabDrag();
    switch (outcome) {
        .none => {},
        .close => self.prefabs_sheet.open = false,
        .place => |index| self.placePrefab(index, self.scene.editor_camera.lookPoint()),
        // Where a dropped model lands: the first surface under the pointer.
        .drop => |drop| {
            const picture = self.content_rect orelse return;
            if (!picture.contains(drop.point)) return;
            self.placePrefab(drop.row, self.dropWorldPoint(picture, drop.point));
        },
        .make => self.makePrefabFromSelection(),
    }
}

/// **What Make prefab would make**: the selected entity's name, or null
/// when nothing is selected or it is inside an instance (only an instance's
/// ROOT can become a prefab of its own — a variant).
pub fn prefabSubject(self: *PreviewPane) ?[]const u8 {
    const world = &self.scene.session.world;
    const entity = self.drawer.state.selected() orelse return null;
    if (!world.isAlive(entity)) return null;
    if (prefab_mod.instanceRoot(world, entity)) |root| {
        if (root != entity) return null;
    }
    return world.getName(entity) orelse "the entity";
}

/// While a `/prefabs` row is dragged over the picture, the picture says
/// what letting go will do — the same pill and accent frame a file dragged
/// in from the desktop gets.
pub fn showPrefabDrag(self: *PreviewPane) void {
    if (self.prefabs_sheet.draggedRow()) |row| {
        const pointer = self.prefabs_sheet.pointer;
        const over_picture = if (self.content_rect) |picture| picture.contains(pointer) else false;
        if (over_picture and !self.prefabs_sheet.rect.contains(pointer)) {
            const hint = std.fmt.bufPrint(&self.drop_hint, "Drop to add {s} here", .{row.name()}) catch "Drop to add it here";
            self.drop_hint_len = hint.len;
            self.drop_point = pointer;
            self.drop_ok = true;
            self.prefab_drag_shown = true;
            return;
        }
    }
    if (self.prefab_drag_shown) {
        self.drop_point = null;
        self.drop_hint_len = 0;
        self.prefab_drag_shown = false;
    }
}

/// **A new instance of `/prefabs` row `index` at `point`** — one
/// `instantiate`, selected, and one direct edit.
pub fn placePrefab(self: *PreviewPane, index: usize, point: math.Vec) void {
    if (index >= self.prefabs_sheet.count) return;
    const row = &self.prefabs_sheet.rows[index];
    // A pending burst must not end up inside this edit's checkpoint.
    self.flushCheckpoint();
    const session = self.scene.session;
    // STANDING on the point: a drop and the look point are surfaces, and a
    // player whose middle is its origin would be half in the floor.
    const root = session.ops().instantiate(.{
        .path = row.path(),
        .position = .{ point[0], point[1], point[2] },
        .standing = true,
    }) catch |err| {
        var buffer: [notice_bytes]u8 = undefined;
        self.setNotice(std.fmt.bufPrint(&buffer, "{s} could not be added ({s})", .{ row.name(), @errorName(err) }) catch "The prefab could not be added");
        return;
    };
    self.drawer.state.select(root);
    var buffer: [notice_bytes]u8 = undefined;
    const caption = std.fmt.bufPrint(&buffer, "Added {s} from {s}", .{ session.world.getName(root) orelse row.name(), row.path() }) catch "Added a prefab";
    self.recordDirectEdit(caption);
    self.prefabs_sheet.refresh(session, self.allocator);
    self.still_revision +%= 1;
}

/// **Make prefab** in the `/prefabs` footer: the selection becomes
/// `prefabs/<name>.json` and its first instance.
pub fn makePrefabFromSelection(self: *PreviewPane) void {
    const entity = self.drawer.state.selected() orelse return;
    self.flushCheckpoint();
    const session = self.scene.session;
    const made = session.ops().makePrefab(self.allocator, .{ .entity = entity }) catch |err| {
        self.prefabs_sheet.setProblem(switch (err) {
            error.PlayInProgress => "Stop the game first: a prefab is made from the scene.",
            error.InvalidField => "That prefab could not be made: a file of that name exists, or it is inside an instance.",
            else => "That prefab could not be made (see the log).",
        });
        return;
    };
    defer Session.freeMadePrefab(self.allocator, made);
    var buffer: [notice_bytes]u8 = undefined;
    const caption = std.fmt.bufPrint(&buffer, "Made prefab {s} from {s}", .{ made.path, session.world.getName(entity) orelse "the entity" }) catch "Made a prefab";
    self.recordDirectEdit(caption);
    self.prefabs_sheet.setProblem("");
    self.prefabs_sheet.refresh(session, self.allocator);
}

/// **Open the `/upgrade` card**: the project's upgrade to this zigame, tried
/// on a copy first (docs/PACKAGING.md → "Upgrading a project").
pub fn openUpgrade(self: *PreviewPane) void {
    self.closeSheets();
    self.upgrade_card.show(self.scene.session);
    self.still_revision +%= 1;
}

/// **Open the `/features` sheet**, "What zigame can do", where it was left; with
/// words, on what they find.
pub fn openFeatures(self: *PreviewPane, words: []const u8) void {
    self.closeSheets();
    self.features_sheet.show(words, self.scene.session);
    self.still_revision +%= 1;
}

/// The same sheet on what came with this version.
pub fn openNews(self: *PreviewPane) void {
    self.openFeatures("");
    self.features_sheet.showNew();
}

/// The `/features` sheet, and what it asked for.
pub fn drawFeaturesSheet(self: *PreviewPane, free: dvui.Rect, scene: ds.GlassSceneHandle) void {
    const rect = sheetRect(free, features_sheet_mod.sheet_width, features_sheet_mod.sheet_height);
    switch (self.features_sheet.draw(.{ .has_project = true, .scene = scene, .rect = rect })) {
        .none => {},
        .close => self.features_sheet.open = false,
        .show => |request| self.tour_requested = request,
        .ask => |feature| {
            self.features_sheet.open = false;
            self.words_requested = feature.ask;
        },
        .open => |feature| feature_door.open(feature.opens, self, false),
        .connect => |feature| {
            feature_door.open(feature.opens, self, false);
            feature_door.connect(feature.opens, self);
        },
    }
}

pub fn openScreens(self: *PreviewPane) void {
    self.closeSheets();
    self.screens_sheet.show(self.scene.session);
    self.still_revision +%= 1;
}

/// **Open the `/scenes` sheet** — the chat's `/scenes` command lands here.
pub fn openScenes(self: *PreviewPane) void {
    self.closeSheets();
    self.scenes_sheet.show(self.scene.session, self.allocator);
    self.still_revision +%= 1;
}

/// **Open the `/publish` sheet** — the chat's `/publish` command and the
/// F1 row land here.
pub fn openPublish(self: *PreviewPane) void {
    self.closeSheets();
    self.publish_sheet.show(self.scene.session, self.allocator);
    self.still_revision +%= 1;
}

pub fn drawPublishSheet(self: *PreviewPane, free: dvui.Rect, scene: ds.GlassSceneHandle) void {
    const rect = sheetRect(free, publish_sheet_mod.sheet_width, publish_sheet_mod.sheet_height);
    const asked = self.publish_sheet.draw(self.scene.session, self.allocator, scene, rect);
    switch (asked) {
        .none => {},
        .close => self.publish_sheet.close(),
        // A target, the itch.io page: one direct edit, captioned
        // `Publish settings: …` so no release's changelog lists it.
        .edited => |caption| self.recordDirectEdit(caption),
        // The release makes its own checkpoint: whatever is pending is
        // committed first, as its own, so the release holds only itself.
        .building => self.flushCheckpoint(),
        .released, .uploaded, .workflow, .connected => |caption| self.setNotice(caption),
    }
    // Building is what the chat may have an offer about (`tips.zig`).
    if (asked == .released) self.built = true;
}

pub fn drawScenesSheet(self: *PreviewPane, free: dvui.Rect, scene: ds.GlassSceneHandle) void {
    const rect = fittedSheetRect(free, .{ .tag = scenes_sheet_mod.sheet_tag, .list = scenes_sheet_mod.list_tag, .width = scenes_sheet_mod.sheet_width, .still = self.scenes_sheet.searching() });
    switch (self.scenes_sheet.draw(self.scene.session, self.allocator, scene, rect)) {
        .none => {},
        .close => {
            self.scenes_sheet.open = false;
            self.scenes_sheet.renaming = null;
        },
        .open => |path| self.openSceneFile(path),
        // A file changed: one direct edit, so one `edit:` checkpoint.
        .edited => |caption| {
            self.afterSceneChange();
            self.recordDirectEdit(caption);
        },
        // What is loaded changed: nothing on disk moved, so a note only.
        .session => |caption| {
            self.afterSceneChange();
            self.setNotice(caption);
        },
    }
}

/// Say which scene new entities go into now.
pub fn noteSceneTarget(self: *PreviewPane) void {
    const set = &self.scene.session.scene_set;
    var buffer: [notice_bytes]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "New entities go into {s}", .{set.pathOf(set.active)}) catch "New entities go into another scene";
    self.setNotice(text);
    if (self.scenes_sheet.open) self.scenes_sheet.refresh(self.scene.session, self.allocator);
    self.still_revision +%= 1;
}

/// The world may have lost entities (an unload, a rename's reload):
/// nothing may stay selected that is gone, and the still picture moved.
pub fn afterSceneChange(self: *PreviewPane) void {
    self.drawer.state.validate(&self.scene.session.world);
    self.scene.syncProjection();
    self.still_revision +%= 1;
}

/// **Open (replace everything with) a scene from `/scenes`**: stop, save
/// every loaded scene to its own file, commit what is owed, then load —
/// the start scene's `SubScenes` come with it. A failed save leaves the
/// sheet open and the world as it was.
pub fn openSceneFile(self: *PreviewPane, path: []const u8) void {
    const session = self.scene.session;
    if (session.play_state != .stopped) self.scene.stop();
    var target_buffer: [256]u8 = undefined;
    const target = target_buffer[0..@min(path.len, target_buffer.len)];
    @memcpy(target, path[0..target.len]);
    self.saveOpenScenes() catch {
        self.scenes_sheet.problem = "Changes could not be saved. The current scene is still open.";
        return;
    };
    self.flushCheckpoint();
    session.ops().loadScene(target) catch {
        self.scenes_sheet.problem = "That scene could not be opened. Run /check to see why.";
        return;
    };
    self.drawer.state.selection.clear();
    self.screen_drag = null;
    self.screen_nodes.clearRetainingCapacity();
    self.scene.syncProjection();
    self.scenes_sheet.refresh(session, self.allocator);
    self.still_revision +%= 1;
    self.setNotice("Opened scene");
}

/// Every loaded scene to its own file, or the one scene as always.
pub fn saveOpenScenes(self: *PreviewPane) !void {
    const session = self.scene.session;
    const scene_ops = @import("../ops/scene_ops.zig");
    if (!scene_ops.savesWholeWorld(session)) return scene_ops.saveAll(session);
    const current = session.scene_path orelse return;
    var copy_buffer: [256]u8 = undefined;
    const copy = copy_buffer[0..@min(current.len, copy_buffer.len)];
    @memcpy(copy, current[0..copy.len]);
    try session.ops().saveScene(copy);
}

pub fn openScreenFile(self: *PreviewPane, path: []const u8) void {
    const session = self.scene.session;
    if (session.play_state != .stopped) self.scene.stop();
    // Save the old world before load_scene replaces it. A failed save
    // leaves this sheet open and the current world intact.
    if (session.scene_path) |current| session.ops().saveScene(current) catch {
        self.screens_sheet.problem = "Changes could not be saved. The current scene is still open.";
        return;
    };
    self.flushCheckpoint();
    session.ops().loadScene(path) catch {
        self.screens_sheet.problem = "That screen could not be opened. Check its scene file.";
        return;
    };
    self.drawer.state.selection.clear();
    self.screen_drag = null;
    self.screen_nodes.clearRetainingCapacity();
    self.scene.syncProjection();
    self.screens_sheet.open = false;
    self.still_revision +%= 1;
    self.setNotice("Opened scene");
}

/// The `/camera` sheet, and what it asked for.
pub fn drawCameraSheet(self: *PreviewPane, free: dvui.Rect, scene: ds.GlassSceneHandle) void {
    const rect = fittedSheetRect(free, .{ .tag = camera_sheet_mod.sheet_tag, .list = camera_sheet_mod.list_tag, .width = camera_sheet_mod.sheet_width });
    switch (self.camera_sheet.draw(self.scene.session, self.allocator, scene, rect)) {
        .none => {},
        .close => {
            self.camera_sheet.open = false;
            self.camera_sheet.renaming = null;
        },
        .go => |slot| self.recallBookmark(slot),
        .save => |slot| self.saveBookmark(slot),
        // A rename or a delete: the sheet made the op call; the edit is
        // recorded here like every other one.
        .edited => |caption| self.recordDirectEdit(caption),
    }
}

/// The `/assets` sheet, and what it asked for.
pub fn drawAssetsSheet(self: *PreviewPane, free: dvui.Rect, scene: ds.GlassSceneHandle) void {
    switch (self.assets.draw(self.scene.session, self.allocator, free, scene)) {
        .none => {},
        .close => self.assets.open = false,
        .select_users => |path| {
            self.selectUsersOf(path);
            self.assets.open = false;
        },
        .deleted => |count| {
            if (count == 0) return;
            var buffer: [notice_bytes]u8 = undefined;
            const caption = std.fmt.bufPrint(&buffer, "Deleted {d} unused asset(s)", .{count}) catch "Deleted the unused assets";
            self.recordDirectEdit(caption);
            // Stop does not bring files back, so this is a version while playing too.
            if (self.scene.session.play_state != .stopped) self.checkpoint(caption);
        },
        .reimported => |path| {
            var buffer: [notice_bytes]u8 = undefined;
            self.setNotice(std.fmt.bufPrint(&buffer, "Re-imported {s}", .{std.fs.path.basename(path)}) catch "Re-imported it");
        },
    }
}

/// The `/input` sheet, and what it asked for.
pub fn drawInputSheet(self: *PreviewPane, free: dvui.Rect, scene: ds.GlassSceneHandle) void {
    const rect = sheetRect(free, input_sheet_mod.sheet_width, input_sheet_mod.sheet_height);
    switch (self.input.draw(self.scene.session, self.allocator, free, scene, rect)) {
        .none => {},
        .close => {
            self.input.open = false;
            self.input.listening = null;
        },
        // A rebind writes `project.json`, which is the project changing —
        // so it is a checkpoint, in the same words the strip shows.
        .rebound => |caption| self.recordDirectEdit(caption),
        .reset => self.recordDirectEdit("Reset the input map to the defaults"),
    }
}

/// The `/settings` sheet, and what it asked for.
pub fn drawSettingsSheet(self: *PreviewPane, free: dvui.Rect, scene: ds.GlassSceneHandle) void {
    const rect = sheetRect(free, settings_sheet_mod.sheet_width, settings_sheet_mod.sheet_height);
    if (self.settings_sheet.page == .input) {
        if (self.input.prepareInput(self.scene.session, self.allocator, &self.settings_sheet.navigation_rects)) |caption| self.recordDirectEdit(caption);
    }
    switch (self.settings_sheet.draw(.{
        .session = self.scene.session,
        .allocator = self.allocator,
        .store = self.settings_store,
        .scene = scene,
        .rect = rect,
        .input = &self.input,
    })) {
        .none => {},
        .close => closeSettings(self),
        // A preference is the editor's, not the project's: it belongs in
        // `editor.json` and in no checkpoint.
        .preference => self.still_revision +%= 1,
        // …and so is the mix, which lasts as long as the session
        // (docs/AUDIO.md → "Buses"). The strip says what moved; the history
        // does not, because nothing in the scene changed.
        .mixed => |caption| self.setNotice(caption),
        .window_saved => self.recordDirectEdit("Window settings saved for the next game run"),
        .physics_saved => self.recordDirectEdit("Updated physics settings"),
        .audio_saved => self.recordDirectEdit("Updated audio settings"),
        .rendering_saved => self.recordDirectEdit("Updated rendering settings"),
        .performance_saved => self.recordDirectEdit("Updated performance settings"),
        .network_saved => self.recordDirectEdit("Updated network settings"),
        .why_slow => {
            closeSettings(self);
            self.perf_overlay.open = true;
            self.perf_overlay.page = .why;
        },
        .metadata_saved => self.recordDirectEdit("Updated project details"),
        .behaviour_turned => |caption| self.recordDirectEdit(caption),
        // The gizmo re-reads the steps from the live manifest every frame
        // (`loadSnap`), so the next Ctrl-drag already uses them.
        .snap_saved => self.recordDirectEdit("Updated snapping steps"),
        // This computer's signing setup is not the project's: a notice,
        // never a checkpoint.
        .signing_saved => self.setNotice("Saved this computer's code signing (never part of the project)"),
        .input_changed => |caption| self.recordDirectEdit(caption),
        // The card is the chat's: the shell carries the request over
        // (`Shell.handOverSheets`), the way the chat's sheet requests
        // come here.
        .open_blender_card => {
            self.blender_card_request = true;
            closeSettings(self);
        },
        // The sign-in is the chat's too: the same hand-over.
        .sign_in_again => {
            self.sign_in_request = true;
            closeSettings(self);
        },
        .set_up_agent => |provider| {
            self.set_up_request = provider;
            closeSettings(self);
        },
    }
}

/// The Settings sheet asked for the chat's Set up Blender card;
/// answered once, then cleared.
pub fn takeBlenderCardRequest(self: *PreviewPane) bool {
    const asked = self.blender_card_request;
    self.blender_card_request = false;
    return asked;
}

/// Settings asked the chat to sign the agent in again; answered once, then
/// cleared.
pub fn takeSignInRequest(self: *PreviewPane) bool {
    const asked = self.sign_in_request;
    self.sign_in_request = false;
    return asked;
}

/// Settings asked for the chat's setup card, for this agent; answered once,
/// then cleared.
pub fn takeSetUpRequest(self: *PreviewPane) ?settings_sheet_mod.Provider {
    const asked = self.set_up_request;
    self.set_up_request = null;
    return asked;
}

/// **Select every entity that names `path`** — what clicking a row of the
/// `/assets` sheet does.
///
/// The scan is generic in the same way the where-used count is
/// (`assets/usage.zig`): every STRING field of every component the registry
/// knows, compared against the path. So `MeshRenderer.mesh`,
/// `Material.base_color_texture`, `Sprite.texture`, `AudioSource.clip` and
/// anything a component added tomorrow calls its file are all found, with
/// no list of field names to keep in step.
pub fn selectUsersOf(self: *PreviewPane, path: []const u8) void {
    const session = self.scene.session;
    const world = &session.world;
    var found: usize = 0;
    var iterator = world.entityIterator();
    while (iterator.next()) |entity| {
        if (!entityNamesAsset(session, entity, path)) continue;
        if (found == 0) self.drawer.state.select(entity) else self.drawer.state.addSelected(entity);
        found += 1;
    }
    var buffer: [notice_bytes]u8 = undefined;
    const name = std.fs.path.basename(path);
    self.setNotice(if (found == 0)
        std.fmt.bufPrint(&buffer, "Nothing in this scene uses {s}", .{name}) catch "Nothing uses it"
    else
        std.fmt.bufPrint(&buffer, "Selected {d} that use {s}", .{ found, name }) catch "Selected its users");
}

pub fn drawShortcutSheet(self: *PreviewPane, free: dvui.Rect, scene: ds.GlassSceneHandle) void {
    const theme = ds.tokens.current;
    var sheet = ds.glass(@src())
        .rect(sheetRect(free, shortcut_sheet_width, 520))
        .scene(scene)
        .tag(shortcut_sheet_tag)
        .gap(0)
        .padding(layout.snap(theme.space_lg))
        .radius(theme.radius_lg)
        .draw();
    defer sheet.deinit();
    // A key opened it (F1, a chip pressed with Enter): the keyboard goes
    // with it (`theme_dvui.focusGlassOnPress`).
    theme_dvui.focusGlassOnPress(sheet);
    // The search has the keyboard, and a field's keys never reach the pane's
    // own Esc (`preview_input.escapeStack`).
    if (dvui.focusedSubwindowId() == dvui.subwindowCurrentId() and self.shortcut_search.escaped()) {
        self.show_shortcuts = false;
        return;
    }

    {
        var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer header.deinit();
        dvui.labelNoFmt(@src(), "Keyboard and mouse", .{}, .{
            .font = ds.fontMedium(theme.font_size_lg),
            .color_text = .{ .color = theme_dvui.onGlass(.primary) },
            .gravity_y = 0.5,
        });
        ds.spacer(@src());
        // Which engine this is: the one place the editor names itself,
        // quiet beside the close button, for a bug report or a question.
        dvui.labelNoFmt(@src(), version_caption, .{}, .{
            .tag = version_caption_tag,
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = theme_dvui.onGlass(.weak) },
            .gravity_y = 0.5,
        });
        if (ds.iconButton(@src(), "close_shortcuts", ds.icons.x).variant(.ghost).draw()) self.show_shortcuts = false;
    }
    {
        // What zigame can do, and the first-launch tour again: the F1 sheet is
        // where a person looks for "how does this work". A line of its own,
        // since the header has no room for both in a small window.
        const ways = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .horizontal,
            .padding = .{ .y = layout.snap(theme.space_sm), .h = layout.snap(theme.space_sm) },
        });
        defer ways.deinit();
        const row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{});
        defer row.deinit();
        if (layout.button(@src(), "What zigame can do", .outlined).tag(shortcut_features_tag).draw()) self.openFeatures("");
        if (layout.button(@src(), "Take the tour", .outlined).tag(shortcut_tour_tag).draw()) {
            self.tour_requested = .basics;
            self.show_shortcuts = false;
        }
    }

    self.shortcut_search.draw(@src(), shortcuts.table.len, .{ .tag = shortcut_search_tag, .clear_tag = shortcut_search_clear_tag, .placeholder = "Search keys and what they do" });
    const query = self.shortcut_search.text();
    // In the order of the list, so a group stays one: Up and Down go through
    // the rows, and a row does nothing when Enter is pressed on it.
    var found: [shortcuts.table.len]bool = undefined;
    var left: usize = 0;
    for (&shortcuts.table, &found) |*entry, *is_found| {
        is_found.* = shortcuts.isFound(query, entry);
        left += @intFromBool(is_found.*);
    }
    _ = self.shortcut_search.settle(left);
    var position: usize = 0;

    var scroll = ds.scrollArea(@src()).expand(.both).draw();
    defer scroll.deinit();
    // ⚠ The scroll bar is drawn OVER the content, not beside it, so a row
    // that fills the width has its last characters under the bar: the sheet
    // read "Add to or remove from the selectio…" (gate run 2026-09-04).
    // The bar's width comes out of the list, once, here.
    var list = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_3xs }, .{
        .expand = .horizontal,
        .padding = .{ .w = shortcut_scrollbar_width },
    });
    defer list.deinit();
    if (left == 0) search_field.nothing(@src(), "key", query);

    inline for (@typeInfo(shortcuts.Group).@"enum".field_names, 0..) |name, group_index| {
        const group = @field(shortcuts.Group, name);
        const is_left = for (&shortcuts.table, &found) |*entry, is_found| {
            if (is_found and entry.group == group) break true;
        } else false;
        if (is_left) dvui.labelNoFmt(@src(), group.title(), .{}, .{
            .id_extra = group_index,
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme.accent },
            .padding = ds.paddingXY(0, theme.space_xs),
        });
        for (shortcuts.table, 0..) |entry, row| {
            if (entry.group != group or !found[row]) continue;
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_md }, .{
                .id_extra = group_index * 1000 + row,
                .expand = .horizontal,
                // The first of what is left.
                .tag = if (position == 0) shortcut_first_key_tag else null,
            });
            defer line.deinit();
            self.shortcut_search.mark(position, line.data());
            position += 1;
            var key_buffer: [40]u8 = undefined;
            dvui.labelNoFmt(@src(), shortcuts.bindingText(&key_buffer, entry.binding), .{}, .{
                .font = ds.fontMono(theme.font_size_sm),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .min_size_content = .{ .w = shortcut_key_width, .h = 0 },
                .max_size_content = .{ .w = shortcut_key_width, .h = dvui.max_float_safe },
            });
            dvui.labelNoFmt(@src(), entry.description, .{}, .{
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.muted) },
                .expand = .horizontal,
            });
        }
    }
}
