//! **`/camera` — the saved camera views**.
//!
//! Nine slots, one per `Ctrl+1…9`. A transient glass sheet like `/assets` and
//! `/input`: each row says which chord recalls it, what it is called, and
//! offers Go to (the name), Rename, "save this view here" and Delete; an empty
//! slot offers only "Save view here". Every change is one of the three
//! bookmark ops — `list_camera_bookmarks`, `set_camera_bookmark`,
//! `delete_camera_bookmark` — the ones `zigame camera` and the agent use, and
//! every change is one direct edit (the preview records it).
//!
//! The file also holds the two conversions between a view and a bookmark
//! (`applyTo`, `requestJson`), because `Ctrl+1…9` and `Ctrl+Shift+1…9` need
//! them as much as the sheet does.
const std = @import("std");

/// The modifier's name in a hint: `Cmd` on macOS, `Ctrl` elsewhere.
const host_look = @import("host_look.zig");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const drawer = @import("inspect_drawer.zig");
const preview_scene = @import("preview_scene.zig");
const model = @import("../project/editor_settings.zig");
const math = @import("../math/vec.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const Session = @import("../ops/ops.zig").Session;
const log = @import("../util/log.zig").scoped(.camera_views);

const FlyCamera = preview_scene.FlyCamera;
const Allocator = std.mem.Allocator;

/// The tag the sheet's panel carries.
pub const sheet_tag = "camera-sheet";
/// "Save this view" in the footer: the first free slot.
pub const save_tag = "camera.save";
pub const close_tag = "camera.close";
/// The list, whose height the sheet takes (`preview_pane.fittedSheetRect`).
pub const list_tag = "camera.list";
/// The rename field while it is open.
pub const name_field_tag = "camera.name";
pub const problem_tag = "camera.problem";

/// Sheet size, logical pixels.
pub const sheet_width: f32 = 460;

/// One tag per slot for a row's controls: `camera.go.3`, `camera.rename.3`, …
/// (a dvui tag must be unique in a frame and outlive it, so they are comptime).
pub fn slotTag(comptime prefix: []const u8, slot: u8) []const u8 {
    const tags = comptime blk: {
        var list: [model.max_slot][]const u8 = undefined;
        for (0..model.max_slot) |index| list[index] = prefix ++ std.fmt.comptimePrint("{d}", .{index + 1});
        break :blk list;
    };
    return tags[slot - model.min_slot];
}

// ─── A view ⇄ a bookmark ─────────────────────────────────────────────────────

/// **Put the editor camera where a bookmark says.** Position, yaw and pitch
/// always; the orthographic zoom only when both the bookmark and the camera are
/// orthographic — the projection itself is the PROJECT's (the fly camera
/// follows the scene camera's, `FlyCamera.adoptProjection`), and flipping it
/// here would have the next frame flip it back and re-adopt the game camera's
/// whole pose over the one just recalled.
pub fn applyTo(bookmark: model.Bookmark, camera: *FlyCamera) void {
    camera.pos = math.vec3(bookmark.position[0], bookmark.position[1], bookmark.position[2]);
    camera.yaw = math.toRadians(bookmark.yaw);
    camera.pitch = math.toRadians(bookmark.pitch);
    if (bookmark.projection == .orthographic and camera.mode == .orthographic) {
        camera.ortho_size = std.math.clamp(bookmark.ortho_size, FlyCamera.min_ortho_size, FlyCamera.max_ortho_size);
    }
}

/// **The view on screen, as a fly camera**: the editor's own, or — with the
/// camera toggle on `game` — the scene camera's pose, so `Ctrl+Shift+N` saves
/// what the person is looking at either way.
pub fn viewCamera(scene: *const preview_scene.PreviewScene) FlyCamera {
    if (scene.active_camera == .editor) return scene.editor_camera;
    const game = world_renderer.gameCamera(&scene.session.world);
    var camera: FlyCamera = .{ .pos = game.pos, .yaw = 0, .pitch = 0, .mode = game.mode, .ortho_size = game.ortho_size };
    camera.aim(game.forward, game.up);
    return camera;
}

/// Round for the file a person reads: a millimetre, a hundredth of a degree.
/// `per_unit` is how many steps make one (1000 for millimetres): DIVIDING by
/// it lands on the f32 nearest the decimal, where multiplying by the step
/// (`3894 * 0.01`) lands one ulp off and the file says 38.940002.
fn rounded(value: f32, per_unit: f32) f32 {
    return @round(value * per_unit) / per_unit;
}

/// **The `set_camera_bookmark` request that saves `camera` into `slot`**:
/// position, yaw (wrapped into (-180, 180], degrees) and pitch, and the
/// projection with its zoom. No name, so an existing slot keeps its own and a
/// new one is `View <slot>`. Null only if `buffer` is too small.
pub fn requestJson(buffer: []u8, slot: u8, camera: FlyCamera) ?[]const u8 {
    // Wrap FIRST, then round: the fly camera's yaw winds up without bound, and
    // wrapping a rounded 758.94 is `@mod` arithmetic that comes back 38.940002.
    var yaw = rounded(model.wrapYaw(std.math.radiansToDegrees(camera.yaw)), 100);
    if (yaw <= -180) yaw = 180;
    const pitch = std.math.clamp(rounded(std.math.radiansToDegrees(camera.pitch), 100), -90, 90);
    return std.fmt.bufPrint(buffer, "{{\"slot\":{d},\"position\":[{d},{d},{d}],\"yaw\":{d},\"pitch\":{d},\"projection\":\"{s}\",\"ortho_size\":{d}}}", .{
        slot,
        rounded(camera.pos[0], 1000),
        rounded(camera.pos[1], 1000),
        rounded(camera.pos[2], 1000),
        yaw,
        pitch,
        @tagName(if (camera.mode == .orthographic) model.Projection.orthographic else model.Projection.perspective),
        std.math.clamp(rounded(camera.ortho_size, 1000), model.min_ortho_size, model.max_ortho_size),
    }) catch null;
}

/// The saved views, through `list_camera_bookmarks`. Names live in `arena`.
pub fn readList(session: *Session, arena: Allocator) !model.List {
    const json = try session.ops().listCameraBookmarks(arena);
    const rows = try std.json.parseFromSliceLeaky([]model.Bookmark, arena, json, .{});
    var list: model.List = .{};
    for (rows) |row| {
        if (row.slot < model.min_slot or row.slot > model.max_slot) continue;
        list.put(row);
    }
    return list;
}

// ─── The sheet ──────────────────────────────────────────────────────────────

/// What the sheet asked the preview to do. Go to and Save need the camera,
/// which is the preview's; a rename or a delete the sheet did itself, and the
/// caption is for the preview's direct-edit record.
pub const Outcome = union(enum) {
    none,
    close,
    go: u8,
    save: u8,
    edited: []const u8,
};

/// One slot as the sheet shows it. Fixed storage: the op's JSON is freed as
/// soon as it is read.
const Row = struct {
    filled: bool = false,
    name_text: [model.max_name_bytes]u8 = @splat(0),
    name_len: u8 = 0,

    fn name(self: *const Row) []const u8 {
        return self.name_text[0..self.name_len];
    }
};

pub const CameraSheet = struct {
    open: bool = false,
    rows: [model.max_slot]Row = @splat(.{}),
    /// The slot whose name field is open, or null.
    renaming: ?u8 = null,
    rename_buffer: [model.max_name_bytes + 1]u8 = @splat(0),
    /// The field held the keyboard last frame. False is a REQUEST: the field
    /// asks for focus until dvui says it has it (focus lands at the end of a
    /// frame, so one ask is not enough — the history sheet's version field).
    rename_focused: bool = false,
    problem: []const u8 = "",
    caption: [96]u8 = @splat(0),
    caption_len: usize = 0,

    pub fn show(self: *CameraSheet, session: *Session, allocator: Allocator) void {
        self.open = true;
        self.renaming = null;
        self.problem = "";
        self.refresh(session, allocator);
    }

    /// Re-read the list through the op — after every change, so the sheet
    /// shows what the file holds.
    pub fn refresh(self: *CameraSheet, session: *Session, allocator: Allocator) void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const list = readList(session, arena.allocator()) catch |err| {
            log.warn("/camera: {s}", .{@errorName(err)});
            self.problem = "The saved views could not be read.";
            return;
        };
        self.rows = @splat(.{});
        for (list.slice()) |bookmark| {
            const row = &self.rows[bookmark.slot - model.min_slot];
            row.filled = true;
            const taken = @min(bookmark.name.len, row.name_text.len);
            @memcpy(row.name_text[0..taken], bookmark.name[0..taken]);
            row.name_len = @intCast(taken);
        }
    }

    /// The first slot nobody uses, or null when all nine are.
    pub fn freeSlot(self: *const CameraSheet) ?u8 {
        for (self.rows, 0..) |row, index| {
            if (!row.filled) return @intCast(index + model.min_slot);
        }
        return null;
    }

    /// The name shown for `slot`, "" when it is empty.
    pub fn nameOf(self: *const CameraSheet, slot: u8) []const u8 {
        return self.rows[slot - model.min_slot].name();
    }

    fn note(self: *CameraSheet, comptime format: []const u8, args: anytype) []const u8 {
        const text = std.fmt.bufPrint(&self.caption, format, args) catch "Changed the camera views";
        self.caption_len = text.len;
        return self.caption[0..self.caption_len];
    }

    fn startRename(self: *CameraSheet, slot: u8) void {
        self.renaming = slot;
        self.rename_focused = false;
        self.problem = "";
        self.rename_buffer = @splat(0);
        const current = self.nameOf(slot);
        @memcpy(self.rename_buffer[0..current.len], current);
    }

    /// Enter in the field, or its ✓: check the name here (so the reason can be
    /// said in words), then `set_camera_bookmark` with only the name.
    fn commitRename(self: *CameraSheet, session: *Session, allocator: Allocator) ?[]const u8 {
        const slot = self.renaming orelse return null;
        const typed = std.mem.trim(u8, std.mem.sliceTo(&self.rename_buffer, 0), " \t");
        if (!model.validName(typed)) {
            self.problem = "Use 1 to 48 characters, not only digits, and not game or editor.";
            return null;
        }
        for (self.rows, 0..) |row, index| {
            if (!row.filled or index + model.min_slot == slot) continue;
            if (std.ascii.eqlIgnoreCase(row.name(), typed)) {
                self.problem = "Another view already has that name.";
                return null;
            }
        }
        var buffer: [160]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        var json: std.json.Stringify = .{ .writer = &writer };
        json.beginObject() catch return null;
        json.objectField("slot") catch return null;
        json.write(slot) catch return null;
        json.objectField("name") catch return null;
        json.write(typed) catch return null;
        json.endObject() catch return null;
        session.ops().setCameraBookmark(writer.buffered()) catch {
            self.problem = "The name could not be saved.";
            return null;
        };
        self.renaming = null;
        self.problem = "";
        const caption = self.note("Renamed camera view {d} to {s}", .{ slot, typed });
        self.refresh(session, allocator);
        return caption;
    }

    fn delete(self: *CameraSheet, session: *Session, allocator: Allocator, slot: u8) ?[]const u8 {
        var key: [4]u8 = undefined;
        const text = std.fmt.bufPrint(&key, "{d}", .{slot}) catch return null;
        var name_buffer: [model.max_name_bytes]u8 = undefined;
        const name = self.nameOf(slot);
        @memcpy(name_buffer[0..name.len], name);
        session.ops().deleteCameraBookmark(text) catch {
            self.problem = "That view could not be removed.";
            return null;
        };
        if (self.renaming == slot) self.renaming = null;
        self.problem = "";
        const caption = self.note("Removed camera view {d} ({s})", .{ slot, name_buffer[0..name.len] });
        self.refresh(session, allocator);
        return caption;
    }

    pub fn draw(self: *CameraSheet, session: *Session, allocator: Allocator, scene: ds.GlassSceneHandle, sheet_rect: dvui.Rect) Outcome {
        const theme = ds.tokens.current;
        var sheet = ds.glass(@src())
            .rect(sheet_rect)
            .scene(scene)
            .tag(sheet_tag)
            .gap(layout.snap(theme.space_sm))
            .padding(layout.snap(theme.space_lg))
            .radius(theme.radius_lg)
            .draw();
        defer sheet.deinit();
        // A placed glass panel does not focus itself: without this every key
        // went on reaching whatever had the keyboard before the sheet opened.
        theme_dvui.focusGlassOnPress(sheet);

        // Esc: close the name field first, then the sheet. Taken before any
        // widget of the sheet draws, because a focused field would eat it.
        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .key) continue;
            const key = event.evt.key;
            if (key.action != .down or key.code != .escape) continue;
            event.handled = true;
            if (self.renaming != null) {
                self.renaming = null;
                self.problem = "";
            } else return .close;
        }

        {
            var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
            });
            defer header.deinit();
            dvui.labelNoFmt(@src(), "Camera views", .{}, .{
                .font = ds.fontMedium(theme.font_size_lg),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
            ds.spacer(@src());
            if (ds.iconButton(@src(), "close_camera_views", ds.icons.x).tag(close_tag).variant(.ghost).size(.sm).draw()) return .close;
        }

        var outcome: Outcome = .none;
        {
            // The list's own viewport: a scroll area reports its whole content
            // as its minimum, so without a cap the footer is pushed off the
            // sheet (the assets sheet's rule).
            var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .both,
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.list_viewport },
            });
            defer viewport.deinit();
            var scroll = ds.scrollArea(@src()).expand(.both).draw();
            defer scroll.deinit();
            var list = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_2xs) }, .{
                .tag = list_tag,
                .expand = .horizontal,
                // The overlay scroll bar's own gutter, so it never covers a
                // row's last button.
                .padding = .{ .w = layout.snap(theme.space_md) },
            });
            defer list.deinit();
            var slot: u8 = model.min_slot;
            while (slot <= model.max_slot) : (slot += 1) {
                const asked = self.drawRow(session, allocator, slot);
                if (asked != .none) outcome = asked;
            }
        }

        {
            var status = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.snap(layout.control_height) },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(layout.control_height) },
            });
            defer status.deinit();
            dvui.labelNoFmt(@src(), if (self.problem.len > 0) self.problem else host_look.text("{primary}+1…9 goes to a view · Ctrl+Shift+1…9 saves one"), .{}, .{
                .gravity_y = 0.5,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = if (self.problem.len > 0) theme.destructive else theme_dvui.onGlass(.weak) },
                .tag = if (self.problem.len > 0) problem_tag else null,
            });
        }
        {
            var footer = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
                .expand = .horizontal,
                .padding = .{ .x = layout.snap(layout.text_inset) },
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
            });
            defer footer.deinit();
            const free = self.freeSlot();
            if (ds.button(@src(), "Save this view").tag(save_tag).disabled(free == null).variant(.filled).size(.sm).draw()) {
                if (free) |slot| outcome = .{ .save = slot };
            }
            if (free == null) {
                dvui.labelNoFmt(@src(), "All nine are used: save over one.", .{}, .{
                    .gravity_y = 0.5,
                    .font = ds.font(theme.font_size_md),
                    .color_text = .{ .color = theme_dvui.onGlass(.weak) },
                });
            }
        }
        return outcome;
    }

    /// One slot: the chord, the name (Go to), Rename, Save over, Delete — or,
    /// empty, "Save view here".
    fn drawRow(self: *CameraSheet, session: *Session, allocator: Allocator, slot: u8) Outcome {
        const theme = ds.tokens.current;
        const renaming = self.renaming == slot;
        // One control height, fixed: the row's own height would otherwise be
        // the tallest thing in it, a font's line box, which lands on a fraction
        // at 175 % (`ui_lint.row_centre`). The name field needs a text entry's
        // cell, so a row that is being renamed is the height the Settings
        // fields use.
        const height = if (renaming) layout.snap(field_height) else layout.control_height;
        var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
            .id_extra = slot,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
        });
        defer line.deinit();

        var key_buffer: [16]u8 = undefined;
        dvui.labelNoFmt(@src(), std.fmt.bufPrint(&key_buffer, "{s}+{d}", .{ host_look.primary(), slot }) catch "", .{}, .{
            .id_extra = slot,
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = theme_dvui.onGlass(.weak) },
            .min_size_content = .{ .w = layout.snap(key_column), .h = 0 },
            .max_size_content = .{ .w = layout.snap(key_column), .h = dvui.max_float_safe },
            .gravity_y = 0.5,
        });

        const row = &self.rows[slot - model.min_slot];
        if (!row.filled) {
            dvui.labelNoFmt(@src(), "empty", .{}, .{
                .id_extra = slot,
                .expand = .horizontal,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.muted) },
                .gravity_y = 0.5,
            });
            if (ds.button(@src(), "Save view here").idExtra(slot).tag(slotTag("camera.save.", slot)).variant(.ghost).size(.sm).draw()) return .{ .save = slot };
            return .none;
        }

        if (renaming) {
            var committed = false;
            {
                var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = slot, .expand = .horizontal, .gravity_y = 0.5, .min_size_content = .{ .w = 0, .h = layout.snap(layout.control_height + 2 * drawer.value_margin) }, .tag = name_field_tag });
                defer cell.deinit();
                // Ask for the keyboard until the field has it, with the old
                // name selected so typing replaces it (see `rename_focused`).
                const field = drawer.textFieldEx(@src(), 0xc00 + @as(usize, slot), &self.rename_buffer, .{
                    .fill_cell = true,
                    .placeholder = "name",
                    .focus_now = !self.rename_focused,
                    .select_on_focus = true,
                });
                self.rename_focused = field.focused;
                if (field.enter_pressed) committed = true;
            }
            if (ds.iconButton(@src(), "camera_rename_ok", ds.icons.check).idExtra(slot).tag(slotTag("camera.rename-ok.", slot)).variant(.accent_ghost).size(.sm).gravityY(0.5).draw()) committed = true;
            if (ds.iconButton(@src(), "camera_rename_cancel", ds.icons.x).idExtra(slot).tag(slotTag("camera.rename-cancel.", slot)).variant(.ghost).size(.sm).gravityY(0.5).draw()) {
                self.renaming = null;
                self.problem = "";
                return .none;
            }
            if (committed) {
                if (self.commitRename(session, allocator)) |caption| return .{ .edited = caption };
            }
            return .none;
        }

        {
            // A long name is cut, so that the buttons after it keep their room.
            var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .id_extra = slot,
                .expand = .horizontal,
                .max_size_content = .{ .w = layout.snap(layout.name_least), .h = dvui.max_float_safe },
            });
            defer cell.deinit();
            if (ds.button(@src(), row.name()).idExtra(slot).tag(slotTag("camera.go.", slot)).variant(.ghost).size(.sm).expand(.horizontal).gravityX(0).draw()) return .{ .go = slot };
        }
        if (ds.iconButton(@src(), "camera_rename", ds.icons.pencil).idExtra(slot).tag(slotTag("camera.rename.", slot)).variant(.ghost).size(.sm).draw()) {
            self.startRename(slot);
            return .none;
        }
        if (ds.iconButton(@src(), "camera_overwrite", ds.icons.camera).idExtra(slot).tag(slotTag("camera.overwrite.", slot)).variant(.ghost).size(.sm).draw()) return .{ .save = slot };
        if (ds.iconButton(@src(), "camera_delete", ds.icons.trash_2).idExtra(slot).tag(slotTag("camera.delete.", slot)).variant(.ghost).size(.sm).draw()) {
            if (self.delete(session, allocator, slot)) |caption| return .{ .edited = caption };
        }
        return .none;
    }
};

/// The chord column, logical pixels: `Ctrl+9` in the small mono face.
const key_column: f32 = 52;
/// A row with a text entry in it: the Settings fields' cell height, whole at
/// 1.0, 1.75 and 2.0. A `ds.textInput` is 28.17 tall with a 4 px margin over and
/// under it, so a cell of 28 clips its text in half and one of 32 its descenders.
const field_height: f32 = 40;

test {
    _ = @import("camera_sheet_tests.zig");
}
