//! **`/assets` — every file in the project, once** (docs/ASSETS.md).
//!
//! A transient sheet, not a browser: it opens on a command,
//! answers one question — *what is in here, who uses it, and can I delete it* —
//! and closes. There is no dock, no tree and no persistent panel, because the
//! project is a folder and the file manager is the file manager.
//!
//! Everything it shows comes from **one op**, `ops.listAssets`, which is the
//! same answer `zigame asset ls` and the agent's `list_assets` tool get. The
//! sheet adds four verbs on top: select the users, delete the unused, reveal in
//! the folder, re-import.
//!
//! ⚠ **Deleting a person's file is the person's decision** (docs/HISTORY.md →
//! "The confirmation card"), as `rollback` is: there is a confirmation card
//! here, and no `remove_asset` MCP tool. The agent's door is `remove_file`
//! (`ops/remove_file_ops.zig`): one file nothing uses, on an approval card, and
//! never one that Undo could not bring back. The op here refuses a used file on
//! its own; the sheet says so rather than offering `--force`.
//!
//! The pure half — filtering, the cursor, the size text, what "unused" means —
//! is at the top and is what the tests drive. The draw is below it.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const api = @import("../ops/api.zig");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const asset_thumbs = @import("asset_thumbs.zig");

const thumbnail = @import("thumbnail.zig");
const git = @import("../history/git.zig");
const Session = @import("../ops/ops.zig").Session;
const child_run = @import("../util/child_run.zig");
const blocking_io = @import("../util/blocking_io.zig");
const program_path = @import("../util/program_path.zig");
const log = @import("../util/log.zig").scoped(.assets);

const Allocator = std.mem.Allocator;

/// The tag the sheet's panel carries, for tests and for `zigame ui dump`.
pub const sheet_tag = "assets-sheet";
/// The filter field's tag.
pub const filter_tag = "assets-filter";
/// The row a keyboard cursor is on.
pub const cursor_tag = "assets-cursor-row";
/// What "Delete unused" asks before it does.
pub const question_tag = "assets-question";

/// Sheet size, logical pixels. Wider than the snapshot sheet because a row
/// carries a thumbnail, a path, a size and two counts.
pub const sheet_width: f32 = 560;
pub const sheet_height: f32 = 460;

/// Rows held at once. A project with more says so rather than growing a buffer
/// under a person who opened a sheet.
pub const max_rows: usize = 512;
/// Longest asset path a row keeps.
pub const max_path_len: usize = 160;
/// Longest place a row keeps.
const max_place_len: usize = 96;
/// The filter field's storage.
pub const filter_bytes: usize = 64;

/// One file under `assets/`, as `ops.listAssets` reported it. Fixed storage:
/// the sheet is a field of `PreviewPane` and a refresh must not allocate.
pub const Row = struct {
    path_buffer: [max_path_len]u8 = @splat(0),
    path_len: usize = 0,
    kind: api.AssetKind = .other,
    bytes: u64 = 0,
    used_by: u32 = 0,
    may_be_used: bool = false,
    has_settings: bool = false,
    place_buffer: [max_place_len]u8 = @splat(0),
    place_len: usize = 0,

    /// The first place that names it, or may: `scripts/shop.lua:12`.
    pub fn place(self: *const Row) []const u8 {
        return self.place_buffer[0..self.place_len];
    }

    pub fn path(self: *const Row) []const u8 {
        return self.path_buffer[0..self.path_len];
    }

    /// The file's own name — what the row shows big.
    pub fn name(self: *const Row) []const u8 {
        return std.fs.path.basenamePosix(self.path());
    }

    /// The folder it is in, without the `assets/` prefix every row shares:
    /// `textures`, `models/props`.
    pub fn folder(self: *const Row) []const u8 {
        const whole = std.fs.path.dirnamePosix(self.path()) orelse return "";
        if (std.mem.startsWith(u8, whole, "assets/")) return whole["assets/".len..];
        return whole;
    }

    pub fn unused(self: *const Row) bool {
        return self.used_by == 0;
    }
};

/// **Does this row survive the filter?** Case-insensitive, over the whole
/// project-relative path, so "tex" finds every texture and "crate" finds
/// `assets/models/crate.glb` as well as `assets/textures/crate.png`.
///
/// One special word: `unused` shows exactly the files nothing points at, which
/// is the question the Delete button is about.
pub fn matches(row: *const Row, filter: []const u8) bool {
    const query = std.mem.trim(u8, filter, " \t");
    if (query.len == 0) return true;
    if (std.ascii.eqlIgnoreCase(query, "unused")) return row.unused();
    return containsIgnoreCase(row.path(), query);
}

/// ⚠ `std.ascii.indexOfIgnoreCase` is **gone** on this Zig master (only
/// `eqlIgnoreCase` and `startsWithIgnoreCase` are left), so the one place the
/// editor needs a case-insensitive substring search spells it out.
fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var start: usize = 0;
    while (start + needle.len <= haystack.len) : (start += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[start..][0..needle.len], needle)) return true;
    }
    return false;
}

/// How many rows survive `filter`.
pub fn visibleCount(rows: []const Row, filter: []const u8) usize {
    var count: usize = 0;
    for (rows) |*row| {
        if (matches(row, filter)) count += 1;
    }
    return count;
}

/// The `index`-th surviving row, or null.
pub fn visibleAt(rows: []const Row, filter: []const u8, index: usize) ?*const Row {
    var seen: usize = 0;
    for (rows) |*row| {
        if (!matches(row, filter)) continue;
        if (seen == index) return row;
        seen += 1;
    }
    return null;
}

/// Move a cursor by `delta` within `count` rows, clamped at both ends.
///
/// Clamped rather than wrapped: a list you can hold Down on and land back at
/// the top is a list you lose your place in, and Home/End are what the two
/// ends are for.
pub fn moveCursor(cursor: usize, count: usize, delta: i32) usize {
    if (count == 0) return 0;
    const last: i64 = @intCast(count - 1);
    const wanted: i64 = @as(i64, @intCast(cursor)) + delta;
    return @intCast(std.math.clamp(wanted, 0, last));
}

/// How many rows nothing points at.
pub fn unusedCount(rows: []const Row) usize {
    var count: usize = 0;
    for (rows) |*row| {
        if (row.unused()) count += 1;
    }
    return count;
}

/// Longest string `sizeText` writes.
pub const max_size_text: usize = 12;

/// **A file size a person reads**: `812 B`, `4.1 kB`, `12.7 MB`. Decimal
/// prefixes, one decimal under 10, none above — the shape a file manager uses,
/// because that is what the number will be compared against.
pub fn sizeText(buffer: []u8, bytes: u64) []const u8 {
    std.debug.assert(buffer.len >= max_size_text);
    if (bytes < 1000) return std.fmt.bufPrint(buffer, "{d} B", .{bytes}) catch "?";
    const units = [_][]const u8{ "kB", "MB", "GB", "TB" };
    // Into kilobytes FIRST, then up the ladder while it still does not fit:
    // dividing after the loop instead answered "0.001 MB" for a kilobyte.
    var value: f64 = @as(f64, @floatFromInt(bytes)) / 1000;
    var unit: usize = 0;
    while (value >= 1000 and unit + 1 < units.len) : (unit += 1) value /= 1000;
    if (value < 10) return std.fmt.bufPrint(buffer, "{d:.1} {s}", .{ value, units[unit] }) catch "?";
    return std.fmt.bufPrint(buffer, "{d:.0} {s}", .{ value, units[unit] }) catch "?";
}

/// Longest string `usersText` writes.
pub const max_users_text: usize = 16;

/// What the "where used" column says. **"unused" rather than "0 users"**: zero
/// is the answer the Delete button acts on, and a word carries that where a
/// digit does not.
pub fn usersText(buffer: []u8, used_by: u32) []const u8 {
    std.debug.assert(buffer.len >= max_users_text);
    return switch (used_by) {
        0 => "unused",
        1 => "1 user",
        else => std.fmt.bufPrint(buffer, "{d} users", .{used_by}) catch "used",
    };
}

/// The icon a kind draws when it has no thumbnail (and beside the name when it
/// does).
pub fn kindIcon(kind: api.AssetKind) []const u8 {
    return switch (kind) {
        .texture => ds.icons.image,
        .model => ds.icons.box,
        .sound => ds.icons.volume_2,
        .font => ds.icons.type_outline,
        .material => ds.icons.palette,
        .other => ds.icons.file,
        .hdri => ds.icons.cloud_sun,
    };
}

/// The dvui cache key for a kind's icon. **One name per SVG**: dvui converts an
/// icon to TinyVG once and remembers it under the name it was given, so a name
/// shared by two different pictures is a rendering error every frame.
pub fn kindIconName(kind: api.AssetKind) [:0]const u8 {
    return switch (kind) {
        .texture => "asset_kind_texture",
        .model => "asset_kind_model",
        .sound => "asset_kind_sound",
        .font => "asset_kind_font",
        .material => "asset_kind_material",
        .other => "asset_kind_other",
        .hdri => "asset_kind_hdri",
    };
}

/// What the sheet asks the preview pane to do after a frame. The sheet owns no
/// selection and makes no checkpoint of what it did; both belong to the pane,
/// which is where every other direct edit is recorded.
pub const Outcome = union(enum) {
    /// Nothing happened this frame.
    none,
    /// Esc, the × or a click outside: close it.
    close,
    /// A row was clicked: select every entity that uses this asset, then close.
    /// The slice points into the sheet's own storage and is valid until the
    /// next `refresh`.
    select_users: []const u8,
    /// `count` unused files were deleted. The pane checkpoints.
    deleted: u32,
    /// One asset's derived data was dropped and rebuilt.
    reimported: []const u8,
};

/// The sheet's state. One instance, owned by `PreviewPane`.
pub const AssetsSheet = struct {
    open: bool = false,
    rows: [max_rows]Row = @splat(.{}),
    row_count: usize = 0,
    /// Files `ops.listAssets` reported past `max_rows`.
    overflow: usize = 0,
    filter: [filter_bytes]u8 = @splat(0),
    /// The keyboard cursor, an index into the FILTERED rows.
    cursor: usize = 0,
    /// The Delete-unused confirmation is showing.
    confirming: bool = false,
    /// A line under the header: what the last verb did, or why it could not.
    notice: [96]u8 = @splat(0),
    notice_len: usize = 0,
    /// Thumbnails, derived once and held for the session.
    thumbs: ?asset_thumbs.Cache = null,

    pub fn deinit(self: *AssetsSheet) void {
        if (self.thumbs) |*cache| cache.deinit();
        self.thumbs = null;
    }

    /// The filter as typed.
    pub fn filterText(self: *const AssetsSheet) []const u8 {
        const end = std.mem.indexOfScalar(u8, &self.filter, 0) orelse self.filter.len;
        return std.mem.trim(u8, self.filter[0..end], " \t");
    }

    pub fn visible(self: *const AssetsSheet) []const Row {
        return self.rows[0..self.row_count];
    }

    pub fn notice_text(self: *const AssetsSheet) []const u8 {
        return self.notice[0..self.notice_len];
    }

    pub fn setNotice(self: *AssetsSheet, text: []const u8) void {
        const length = @min(text.len, self.notice.len);
        @memcpy(self.notice[0..length], text[0..length]);
        self.notice_len = length;
    }

    /// **Open the sheet on a fresh list.** `filter` pre-fills the field, so
    /// `/assets unused` opens on exactly the deletable files.
    pub fn show(self: *AssetsSheet, session: *Session, allocator: Allocator, filter: []const u8) void {
        self.open = true;
        self.confirming = false;
        self.cursor = 0;
        self.notice_len = 0;
        theme_dvui.fillField(&self.filter, filter);
        self.refresh(session, allocator);
    }

    /// Re-read `ops.listAssets` into the fixed rows. Called on open and after
    /// any verb that changes the folder.
    pub fn refresh(self: *AssetsSheet, session: *Session, allocator: Allocator) void {
        self.row_count = 0;
        self.overflow = 0;
        const listed = session.ops().listAssets(allocator) catch |err| {
            log.warn("list_assets: {s}", .{@errorName(err)});
            self.setNotice("The asset list could not be read");
            return;
        };
        defer Session.freeAssetSummaries(allocator, listed);
        for (listed) |summary| {
            if (self.row_count == max_rows) {
                self.overflow += 1;
                continue;
            }
            var row: Row = .{
                .kind = summary.kind,
                .bytes = summary.bytes,
                .used_by = summary.used_by,
                .may_be_used = summary.may_be_used,
                .has_settings = summary.has_settings,
            };
            // One that has no room is left out: a part of it names no file.
            if (summary.used_in.len <= max_place_len) {
                @memcpy(row.place_buffer[0..summary.used_in.len], summary.used_in);
                row.place_len = summary.used_in.len;
            }
            const length = @min(summary.path.len, max_path_len);
            @memcpy(row.path_buffer[0..length], summary.path[0..length]);
            row.path_len = length;
            self.rows[self.row_count] = row;
            self.row_count += 1;
        }
        const count = visibleCount(self.visible(), self.filterText());
        if (self.cursor >= count) self.cursor = if (count == 0) 0 else count - 1;
    }

    /// **Delete every unused file**, through the same `removeAsset` op the CLI
    /// calls — which refuses a used one, so a file that gained a user between
    /// the list and the click is kept and counted, not forced. A version is
    /// saved first, and without one nothing is deleted. A file that is not in it
    /// is kept too: Undo could not bring it back.
    pub fn deleteUnused(self: *AssetsSheet, session: *Session, allocator: Allocator) u32 {
        const some = unusedCount(self.visible()) != 0;
        if (some and !self.saveVersion(session, allocator)) return 0;
        const names = if (some) namesInVersion(session, allocator) else null;
        defer if (names) |list| allocator.free(list);
        var deleted: u32 = 0;
        var refused: u32 = 0;
        var kept: u32 = 0;
        // Over a COPY of the paths, because the op invalidates nothing here but
        // `refresh` below rewrites every row.
        for (0..self.row_count) |index| {
            const row = &self.rows[index];
            if (!row.unused()) continue;
            var path_buffer: [max_path_len]u8 = undefined;
            const path = path_buffer[0..row.path_len];
            @memcpy(path, row.path());
            if (!isAmong(path, names orelse "")) {
                log.warn("{s} is kept: no version holds it", .{path});
                kept += 1;
                continue;
            }
            session.ops().removeAsset(.{ .path = path }) catch |err| {
                log.warn("asset rm {s}: {s}", .{ path, @errorName(err) });
                refused += 1;
                continue;
            };
            if (self.thumbs) |*cache| cache.forget(path);
            deleted += 1;
        }
        self.refresh(session, allocator);
        var buffer: [96]u8 = undefined;
        if (deleted == 0 and refused == 0 and kept == 0) {
            self.setNotice("Nothing to delete: every file has a user");
        } else if (refused > 0) {
            self.setNotice(std.fmt.bufPrint(&buffer, "Deleted {d}; {d} could not be deleted", .{ deleted, refused + kept }) catch "Deleted some");
        } else if (kept > 0) {
            self.setNotice(std.fmt.bufPrint(&buffer, "Deleted {d}; kept {d} that Undo could not bring back", .{ deleted, kept }) catch "Deleted some");
        } else {
            self.setNotice(std.fmt.bufPrint(&buffer, "Deleted {d} unused file(s)", .{deleted}) catch "Deleted them");
        }
        return deleted;
    }

    /// The files under `assets/` that the last version holds, with a zero after each.
    /// What `.gitignore` leaves out is not among them, nor what is in a repository of
    /// its own. Null when git can't say.
    fn namesInVersion(session: *Session, allocator: Allocator) ?[]u8 {
        var runner: git.Runner = .{ .io = session.io, .root = session.project.root };
        return runner.output(allocator, &.{ "ls-tree", "-r", "-z", "--name-only", "HEAD", "assets/" }) catch null;
    }

    fn isAmong(path: []const u8, names: []const u8) bool {
        var each = std.mem.splitScalar(u8, names, 0);
        while (each.next()) |name| if (std.mem.eql(u8, name, path)) return true;
        return false;
    }

    /// A file that was added since the last version is in none, and would be
    /// gone for good.
    fn saveVersion(self: *AssetsSheet, session: *Session, allocator: Allocator) bool {
        const saved = session.ops().checkpoint(allocator, .{
            .summary = "Before deleting the unused assets",
            .kind = .direct_edit,
        }) catch |err| {
            log.warn("nothing is deleted without a version: {s}", .{@errorName(err)});
            self.setNotice("Nothing was deleted: no version could be saved first");
            return false;
        };
        Session.freeCheckpointResult(allocator, saved);
        return true;
    }

    /// **Re-import**: drop what the engine derived from this file — the
    /// renderer's cached texture or mesh, the collision geometry built from a
    /// model, the sounds playing a clip, and the thumbnail — so the next frame
    /// reads it again. That is exactly what a hot reload does, through the same
    /// door (`Session.onAssetChanged`), so the two cannot drift apart.
    pub fn reimport(self: *AssetsSheet, session: *Session, allocator: Allocator, path: []const u8) void {
        session.onAssetChanged(path, .modified);
        if (self.thumbs) |*cache| cache.forget(path);
        var thumb_buffer: [96]u8 = undefined;
        const thumb = asset_thumbs.thumbPath(&thumb_buffer, path);
        if (session.project.resolve(allocator, thumb)) |absolute| {
            defer allocator.free(absolute);
            std.Io.Dir.cwd().deleteFile(session.io, absolute) catch {};
        } else |_| {}
        var buffer: [96]u8 = undefined;
        self.setNotice(std.fmt.bufPrint(&buffer, "Re-imported {s}", .{std.fs.path.basenamePosix(path)}) catch "Re-imported it");
    }

    /// **Show the file in the platform's file manager.** Best effort and
    /// silent: a machine with no desktop simply does nothing, and the sheet
    /// says what it tried.
    pub fn reveal(self: *AssetsSheet, session: *Session, allocator: Allocator, path: []const u8) void {
        const absolute = session.project.resolve(allocator, path) catch return;
        defer allocator.free(absolute);
        const argv: []const []const u8 = switch (@import("builtin").os.tag) {
            // `/select,` opens the folder with the file highlighted, which is
            // what "reveal" means; there is no space after the comma.
            .windows => &.{ "explorer.exe", "/select,", absolute },
            .macos => &.{ "open", "-R", absolute },
            else => &.{ "xdg-open", std.fs.path.dirname(absolute) orelse "." },
        };
        // `run` and not a detached spawn: `std.process.Child` has no `deinit`
        // on this master, so a spawned-and-forgotten process leaks its handle.
        // Every file manager here RETURNS as soon as it has handed the request
        // over (explorer answers 1 and exits; `xdg-open` and `open` fork), so
        // the wait is a few milliseconds on a deliberate click.
        // The file manager from PATH, never from the working directory (which
        // may be the project: util/program_path.zig).
        const program = (program_path.find(allocator, blocking_io.io(), argv[0]) catch null) orelse {
            log.warn("reveal {s}: {s} is not on PATH", .{ path, argv[0] });
            self.setNotice("The file manager could not be opened");
            return;
        };
        defer allocator.free(program);
        var resolved_buffer: [3][]const u8 = undefined;
        const resolved = resolved_buffer[0..argv.len];
        @memcpy(resolved, argv);
        resolved[0] = program;
        const finished = child_run.runUnheld(allocator, blocking_io.io(), .{ .argv = resolved }) catch |err| {
            log.warn("reveal {s}: {s}", .{ path, @errorName(err) });
            self.setNotice("The file manager could not be opened");
            return;
        };
        allocator.free(finished.stdout);
        allocator.free(finished.stderr);
        var buffer: [96]u8 = undefined;
        self.setNotice(std.fmt.bufPrint(&buffer, "Revealed {s}", .{std.fs.path.basenamePosix(path)}) catch "Revealed it");
    }

    // ─── The frame ──────────────────────────────────────────────────────────

    /// Draw the sheet over `free` — the part of the picture the drawer has not
    /// taken — sampling `scene`, the preview's one backdrop capture.
    pub fn draw(
        self: *AssetsSheet,
        session: *Session,
        allocator: Allocator,
        free: dvui.Rect,
        scene: ds.GlassSceneHandle,
    ) Outcome {
        const theme = ds.tokens.current;
        var panel = ds.glass(@src())
            .rect(sheetRect(free))
            .scene(scene)
            .tag(sheet_tag)
            .gap(theme.space_sm)
            .padding(layout.snap(theme.space_lg))
            .radius(theme.radius_lg)
            .draw();
        defer panel.deinit();
        if (panel.floater) |floating| focusSheet(floating);

        var outcome: Outcome = .none;
        {
            // One CONTROL HEIGHT, stated: the row's own height is otherwise
            // the tallest thing in it (a font's line box), which lands on a
            // fraction at 175 % and takes every centred child with it
            // (`ui_lint.row_centre`).
            var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
            });
            defer header.deinit();
            dvui.labelNoFmt(@src(), "Assets", .{}, .{
                .font = ds.fontMedium(theme.font_size_lg),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
            var count_buffer: [48]u8 = undefined;
            const unused = unusedCount(self.visible());
            const summary = std.fmt.bufPrint(&count_buffer, "{d} files · {d} unused", .{ self.row_count, unused }) catch "";
            dvui.labelNoFmt(@src(), summary, .{ .ellipsize = true }, .{
                .font = ds.fontMono(theme.font_size_sm),
                .color_text = .{ .color = theme_dvui.onGlass(.weak) },
                .gravity_y = 0.5,
                .expand = .horizontal,
            });
            if (ds.iconButton(@src(), "close_assets", ds.icons.x).variant(.ghost).size(.sm).draw()) {
                return .close;
            }
        }

        {
            // The field is wrapped so the row can carry a TAG: `ds.textInput`
            // has no door for one, and a test that cannot find the filter
            // cannot type into it.
            var field = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                // A cell of exactly one control height: a text input's own
                // height is its FONT's line box plus its padding, which is
                // 28.17 logical here — a third of a physical pixel at 175 %,
                // inherited by the list under it and by every row of the list
                // (the trap `inspect_drawer.textFieldEx` documents).
                .min_size_content = .{ .w = 0, .h = filter_cell_height },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = filter_cell_height },
                .tag = filter_tag,
            });
            defer field.deinit();
            // `_ =`: the design system's `draw()` reports Enter and focus now
            // (dvui-ds `0c43a12`); this field wants neither.
            _ = ds.textInput(@src(), &self.filter)
                .size(.sm)
                .placeholder("filter by name, folder or \"unused\"")
                .expand(.horizontal)
                .draw();
        }

        if (self.notice_len > 0) {
            dvui.labelNoFmt(@src(), self.notice_text(), .{ .ellipsize = true }, .{
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.muted) },
                .expand = .horizontal,
            });
        }

        if (self.confirming) {
            if (self.drawConfirm(session, allocator)) |count| outcome = .{ .deleted = count };
            return outcome;
        }

        const filter = self.filterText();
        const count = visibleCount(self.visible(), filter);
        if (count == 0) {
            dvui.labelNoFmt(@src(), if (self.row_count == 0)
                "Nothing in assets/ yet — drop a picture, model or sound on the picture."
            else
                "No file matches this filter.", .{}, .{
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.muted) },
                .expand = .horizontal,
            });
        } else {
            if (self.drawRows(session, filter, count)) |chosen| outcome = .{ .select_users = chosen };
        }

        {
            // ⚠ **An inner box, so the action row is not a GRID ROW.**
            // `ui_lint.column` compares every stacked row of comparable height
            // inside one container and asks their value columns to line up —
            // and the header (a title, a readout, a close button) and this row
            // (three buttons) are two rows of one container with nothing to
            // line up with each other. One child each is the shape that says
            // "these are not a table".
            var actions_row = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .gravity_y = 1.0,
            });
            defer actions_row.deinit();
            var actions = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
            });
            defer actions.deinit();
            const current = visibleAt(self.visible(), filter, self.cursor);
            const unused = unusedCount(self.visible());
            if (ds.button(@src(), "Delete unused")
                .variant(.outlined)
                .size(.sm)
                .icon("delete_unused", ds.icons.trash_2)
                .iconFirst()
                .disabled(unused == 0)
                .draw())
            {
                self.confirming = true;
            }
            if (ds.button(@src(), "Reveal")
                .variant(.ghost)
                .size(.sm)
                .icon("reveal_asset", ds.icons.folder_open)
                .iconFirst()
                .disabled(current == null)
                .draw())
            {
                if (current) |row| self.reveal(session, allocator, row.path());
            }
            if (ds.button(@src(), "Re-import")
                .variant(.ghost)
                .size(.sm)
                .icon("reimport_asset", ds.icons.refresh_cw)
                .iconFirst()
                .disabled(current == null)
                .draw())
            {
                if (current) |row| {
                    self.reimport(session, allocator, row.path());
                    outcome = .{ .reimported = row.path() };
                }
            }
        }

        if (self.handleKeys(filter, count)) |chosen| {
            if (chosen == .close) return .close;
            if (visibleAt(self.visible(), filter, self.cursor)) |row| return .{ .select_users = row.path() };
        }
        return outcome;
    }

    /// The keyboard: up/down move the cursor, Enter takes the row, Esc closes.
    /// Taken AFTER the widgets have drawn, so the filter field keeps the keys
    /// it needs while it has focus.
    fn handleKeys(self: *AssetsSheet, filter: []const u8, count: usize) ?KeyResult {
        var result: ?KeyResult = null;
        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .key) continue;
            const key = event.evt.key;
            if (key.action == .up) continue;
            switch (key.code) {
                .escape => {
                    event.handled = true;
                    result = .close;
                },
                .down => {
                    event.handled = true;
                    self.cursor = moveCursor(self.cursor, count, 1);
                },
                .up => {
                    event.handled = true;
                    self.cursor = moveCursor(self.cursor, count, -1);
                },
                .home => {
                    event.handled = true;
                    self.cursor = 0;
                },
                .end => {
                    event.handled = true;
                    self.cursor = moveCursor(self.cursor, count, @intCast(count));
                },
                .enter, .kp_enter => {
                    if (visibleAt(self.visible(), filter, self.cursor) == null) continue;
                    event.handled = true;
                    result = .take;
                },
                else => {},
            }
        }
        return result;
    }

    /// The list. Returns the path of a row that was clicked.
    fn drawRows(self: *AssetsSheet, session: *Session, filter: []const u8, count: usize) ?[]const u8 {
        const theme = ds.tokens.current;
        // The same viewport cap the drawer and the history sheet use: a scroll
        // area reports its whole content height as its minimum, so without this
        // the list pushes the action row off the bottom edge.
        var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .max_size_content = .{ .w = dvui.max_float_safe, .h = 25 },
        });
        defer viewport.deinit();
        var scroll = ds.scrollArea(@src()).expand(.both).draw();
        defer scroll.deinit();
        var list = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .expand = .horizontal });
        defer list.deinit();

        var chosen: ?[]const u8 = null;
        for (0..count) |index| {
            const row = visibleAt(self.visible(), filter, index) orelse break;
            if (self.drawRow(session, row, index, index == self.cursor)) chosen = row.path();
        }
        return chosen;
    }

    fn drawRow(self: *AssetsSheet, session: *Session, row: *const Row, index: usize, is_cursor: bool) bool {
        const theme = ds.tokens.current;
        // ⚠ **The row's top edge is half a PHYSICAL pixel off at 175 %, and it
        // is not this row's to fix.** Every row of the list reports the same
        // −0.5 (`ui_lint.snapped`), the whole stack moves together, and neither
        // a snapped origin on the list nor one on the row itself moves it: the
        // fraction is introduced by the glass panel around them, which strokes
        // its hairline CENTRED on its own edge. It is the same class as the
        // design system's `button.zig:526` in `tests/ui/lint-baseline.json`,
        // and it is counted (never ignored) by `ui_shots_tests.zig`.
        var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
            .id_extra = index,
            .expand = .horizontal,
            // **A fixed height**, not a floor: two stacked labels make the row
            // as tall as their two line boxes, which is 63.49 logical — a third
            // of a physical pixel at 175 %, inherited by every row below it and
            // by the plate and the icon inside each one.
            .min_size_content = .{ .w = 0, .h = thumb_row_height },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = thumb_row_height },
            .background = is_cursor,
            // The selected row is the design system's tonal surface, not the
            // accent at an alpha over the sheet: alpha over a near-black surface
            // composites every blue to the same navy (dvui-ds `d800c43`).
            .color_fill = .{ .color = theme.accentSoft() },
            .corners = dvui.CornerRect.round(theme.radius_sm),
            .padding = ds.paddingXY(theme.space_2xs, theme.space_2xs),
            // The tag is the row's NAME as well as the cursor's mark, so a
            // scenario can aim at any row.
            .tag = if (is_cursor) cursor_tag else null,
            .name = "assets-row-button",
        });
        defer line.deinit();
        var hovered = false;
        const clicked = dvui.clicked(line.data(), .{ .hovered = &hovered });

        self.drawThumbnail(session, row, index);

        {
            // **Two lines at the scale's line heights** (20 + 4 + 16 = 40, on
            // the grid and centred 4 px into the 48 px row): each label is
            // exactly its line height tall, its letters centred in it as a
            // browser centres them in a line box. With a label's own padding
            // above and below each line the pair was 48.5 tall in 48 and the
            // detail line lost its descenders.
            var text = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
                .id_extra = index,
                .expand = .horizontal,
                .gravity_y = 0.5,
            });
            defer text.deinit();
            const name_line: dvui.Size = .{ .w = 0, .h = theme.line_height_md };
            dvui.labelNoFmt(@src(), row.name(), .{ .ellipsize = true, .align_y = 0.5 }, .{
                .id_extra = index,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .expand = .horizontal,
                .padding = .{ .x = 6, .w = 6 },
                .min_size_content = name_line,
                .max_size_content = .{ .w = dvui.max_float_safe, .h = name_line.h },
            });
            var size_buffer: [max_size_text]u8 = undefined;
            var users_buffer: [max_users_text]u8 = undefined;
            var detail_buffer: [max_path_len + max_place_len + 64]u8 = undefined;
            const detail = std.fmt.bufPrint(&detail_buffer, "{s} · {s} · {s}{s}{s}{s}", .{
                row.folder(),
                sizeText(&size_buffer, row.bytes),
                if (row.may_be_used) "may be used" else usersText(&users_buffer, row.used_by),
                if (row.has_settings) " · settings" else "",
                if (row.place_len != 0) " · " else "",
                row.place(),
            }) catch "";
            // On the selected row's tonal fill the quiet inks drop under 4.5:1
            // (4.10:1, `contrast_tests.zig`'s highlight rule): the fill's own
            // ink, as the tree's selected row does.
            const detail_line: dvui.Size = .{ .w = 0, .h = theme.line_height_sm };
            dvui.labelNoFmt(@src(), detail, .{ .ellipsize = true, .align_y = 0.5 }, .{
                .id_extra = index,
                .font = ds.fontMono(theme.font_size_sm),
                .color_text = .{ .color = if (is_cursor) theme.accentOnSoft() else if (row.unused()) theme_dvui.onGlass(.weak) else theme_dvui.onGlass(.muted) },
                .expand = .horizontal,
                .padding = .{ .x = 6, .w = 6 },
                .min_size_content = detail_line,
                .max_size_content = .{ .w = dvui.max_float_safe, .h = detail_line.h },
            });
        }

        // **The whole row is the target**, not a button inside it: clicking a
        // row is what selects the asset's users (the brief's own wording), and
        // a button beside the text was a second lane every row then had to line
        // its edges up with (`ui_lint.column`).
        return clicked;
    }

    /// The row's picture, or the kind's icon while there is none. **Never a
    /// text glyph**: the checkpoint strip's missing thumbnail read as dvui's
    /// missing-glyph box on the live drive, which is the one thing a
    /// placeholder must not look like.
    fn drawThumbnail(self: *AssetsSheet, session: *Session, row: *const Row, index: usize) void {
        const theme = ds.tokens.current;
        var plate = dvui.box(@src(), .{}, .{
            .id_extra = index,
            .min_size_content = .{ .w = thumb_slot_width, .h = thumb_slot_height },
            .max_size_content = .{ .w = thumb_slot_width, .h = thumb_slot_height },
            .background = true,
            .color_fill = .{ .color = theme.surface_2 },
            .corners = dvui.CornerRect.round(theme.radius_sm),
            .gravity_y = 0.5,
        });
        defer plate.deinit();

        if (self.thumbs == null) self.thumbs = asset_thumbs.Cache.init(session.allocator);
        const bytes = if (self.thumbs) |*cache| cache.get(session, row.path(), row.kind) else null;
        if (bytes) |picture| {
            // Shrunk on the CPU to the slot's physical pixels and drawn one
            // texel per pixel (`thumbnail.zig`): the 128 x 96 file squeezed by
            // the sampler into 84 x 63 at 175 % lost every other hairline.
            if (thumbnail.draw(@src(), picture, .{ .w = thumb_slot_width, .h = thumb_slot_height }, .{
                .id_extra = index,
                .gravity_x = 0.5,
                .gravity_y = 0.5,
                .corners = dvui.CornerRect.round(theme.radius_sm),
            })) return;
        }
        // ⚠ **`dvui.icon` takes TinyVG, and `ds.icons.*` are SVG** — handing it
        // the SVG bytes logs `InvalidData` from the TinyVG parser every frame
        // and draws nothing. `ds.Source.namedIcon(...).resolveToTvg()` is the
        // conversion (cached under the NAME, which is why every kind needs its
        // own: one name with two pictures hands the second caller the first
        // one's mesh).
        // `icon_md`, not `icon_lg`: 20 logical is 35 PHYSICAL at 175 %, an odd
        // number centred in an even plate, which is a half pixel no position
        // can fix. 16 is 28 — even, like the plate.
        const glyph = layout.snap(theme.icon_md);
        const color = theme_dvui.onGlass(.weak);
        // `inline else` because the name is a COMPTIME parameter: it is the
        // cache key, so it cannot come from a runtime value.
        switch (row.kind) {
            inline else => |kind| {
                if (ds.Source.namedIcon(kindIconName(kind), kindIcon(kind)).resolveToTvg()) |resolved| {
                    dvui.icon(@src(), resolved.name, resolved.bytes, .{
                        .fill_color = .{ .color = color },
                        .stroke_color = .{ .color = color },
                    }, .{
                        .id_extra = index,
                        .min_size_content = .{ .w = glyph, .h = glyph },
                        .gravity_x = 0.5,
                        .gravity_y = 0.5,
                    });
                }
            },
        }
    }

    /// **The confirmation card**, the same shape rollback's has: what will
    /// happen, in files, and two buttons that say what they do.
    fn drawConfirm(self: *AssetsSheet, session: *Session, allocator: Allocator) ?u32 {
        const theme = ds.tokens.current;
        const unused = unusedCount(self.visible());
        var card = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{
            .expand = .horizontal,
            .background = true,
            .color_fill = .{ .color = theme.surface_2 },
            .corners = dvui.CornerRect.round(theme.radius_md),
            .padding = ds.padding(layout.snap(theme.space_md)),
        });
        defer card.deinit();

        // One line, and what does not fit in it is cut off at the end.
        var question_buffer: [128]u8 = undefined;
        const question = if (unused == 1)
            "Delete the one file that nothing points at? Undo brings it back."
        else
            std.fmt.bufPrint(&question_buffer, "Delete {d} files that nothing points at? Undo brings them back.", .{unused}) catch unreachable;
        dvui.labelNoFmt(@src(), question, .{}, .{
            .tag = question_tag,
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.primary) },
            .expand = .horizontal,
        });

        var buttons = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
        });
        defer buttons.deinit();
        if (ds.button(@src(), "Delete them").variant(.danger).size(.sm).draw()) {
            self.confirming = false;
            return self.deleteUnused(session, allocator);
        }
        if (ds.button(@src(), "Keep them").variant(.ghost).size(.sm).draw()) {
            self.confirming = false;
        }
        return null;
    }
};

/// What `handleKeys` answers with.
const KeyResult = enum { close, take };

/// The row's thumbnail plate and the row's own height, logical pixels. 4:3, the
/// ratio `asset_thumbs` renders.
pub const thumb_slot_width: f32 = 48;
pub const thumb_slot_height: f32 = 36;
/// The filter's cell. A `ds.textInput` is 28.17 logical tall (its font's line
/// box plus its padding) and carries a 4 px margin on each side, so a cell of
/// 28 clips the text in half and one of 32 still cuts its descenders — seen in
/// `tests/ui/assets_sheet@1.75.png` before this number was 40, which is whole
/// at 1.0, 1.75 and 2.0 and leaves the field its own height.
pub const filter_cell_height: f32 = 40;

/// The row's own height. **On the 4 px grid and EVEN**, so a plate centred in
/// it and an icon centred in the plate both land on whole physical pixels at
/// 1.0, 1.75 and 2.0.
pub const thumb_row_height: f32 = 48;

/// The sheet centred on the free area, clamped to it — the same rule the F1 and
/// Load-snapshot sheets follow.
pub fn sheetRect(free: dvui.Rect) dvui.Rect {
    const scale = dvui.windowNaturalScale();
    const width = @min(sheet_width, @max(0, free.w - 2 * ds.tokens.current.space_md));
    const height = @min(sheet_height, @max(0, free.h - 2 * ds.tokens.current.space_md));
    _ = scale;
    return .{
        .x = layout.snap(free.x + (free.w - width) / 2),
        .y = layout.snap(free.y + (free.h - height) / 2),
        .w = width,
        .h = height,
    };
}

/// Give the sheet's subwindow the keyboard, the same bargain the history
/// sheet's `focusSheet` strikes: on the frame it opens, and on any press
/// inside it — a `FloatingWidget` does not focus itself, and dvui sends keys to
/// the FOCUSED subwindow's focused widget, so without this the filter field can
/// never be typed in.
fn focusSheet(floating: *dvui.FloatingWidget) void {
    const id = floating.data().id;
    if (dvui.firstFrame(id)) {
        dvui.focusSubwindow(id, null);
        return;
    }
    const rect = floating.data().rectScale().r;
    for (dvui.events()) |*event| {
        if (event.evt != .mouse) continue;
        const mouse = event.evt.mouse;
        if (mouse.action != .press or !rect.contains(mouse.p)) continue;
        dvui.focusSubwindow(id, event.num);
    }
}

test {
    _ = @import("assets_sheet_tests.zig");
}
