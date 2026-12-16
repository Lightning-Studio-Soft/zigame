//! **A bundled font comes into the project** (docs/ASSETS.md → "Bundled
//! fonts"). zigame ships ten display faces (`project/bundled_fonts.zig`); a
//! project that names one gets a copy, so it stays plain files and a packaged
//! or browser game carries only the faces it uses:
//!
//!   assets/fonts/<folder>/<file>.ttf   the file, byte for byte
//!   assets/fonts/<folder>/OFL.txt      its licence, which travels with it
//!   project.json  fonts.<name>         the entry a theme, style, Text or Label resolves
//!   credits.json  assets/fonts/<folder>/   author, source, OFL-1.1 (and CREDITS.md)
//!
//! The doors that copy: `set_theme` (every face the theme and its styles name,
//! and any it is asked for by `fonts`), a hand edit of the theme reloaded from
//! disk (`hot_reload_ops`), and `zigame theme <dir> fonts add`. Opening a
//! project never writes: a name nothing copied is `zigame check`'s warning.
//! `list_fonts` answers every face a project can name.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const bundled = @import("../project/bundled_fonts.zig");
const project_mod = @import("../project/project.zig");
const project_fonts = @import("../project/fonts.zig");
const credits_mod = @import("../assets/credits.zig");
const ui = @import("../ui/mod.zig");
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;
const Theme = ui.theme.Theme;

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// The faces one call copied, out of the static table: nothing to free.
pub const Copied = struct {
    fonts: [bundled.all.len]*const bundled.Font = undefined,
    count: usize = 0,

    pub fn slice(self: *const Copied) []const *const bundled.Font {
        return self.fonts[0..self.count];
    }
};

/// Most names a theme can carry: its own font and one per style.
pub const max_theme_names = 1 + ui.theme.max_styles;

/// The font names `theme` uses: its own and each style's, empty ones left out.
pub fn themeFontNames(theme: *const Theme, out: *[max_theme_names][]const u8) []const []const u8 {
    var count: usize = 0;
    if (theme.getFont().len > 0) {
        out[count] = theme.getFont();
        count += 1;
    }
    for (theme.styles[0..theme.style_count]) |*style| {
        if (style.getFont().len == 0) continue;
        out[count] = style.getFont();
        count += 1;
    }
    return out[0..count];
}

/// **Copy every bundled face among `names` the project has no font of that
/// name for.** A name the project already has is its own and is left alone
/// (an imported "Bungee" wins over ours); `sans` and `mono` are the engine's.
/// A name zigame does not bundle is left too — it may be a face still to be
/// imported, or a typo `check` reports — unless `strict`, where it is refused
/// (`set_theme`'s `fonts`, `zigame theme <dir> fonts add`).
pub fn ensure(self: *Session, names: []const []const u8, strict: bool) api.Error!Copied {
    var copied = Copied{};
    for (names) |name| {
        if (name.len == 0 or project_mod.Project.isReservedFontName(name)) {
            if (strict) return refuse(name, "is one of the engine's own faces");
            continue;
        }
        if (self.project.manifest().fontPath(name) != null) continue;
        const font = bundled.find(name) orelse {
            if (strict) return refuse(name, "is not a font zigame bundles (" ++ bundled.name_list ++ ")");
            continue;
        };
        if (alreadyCopied(&copied, font)) continue;
        try copyOne(self, font);
        copied.fonts[copied.count] = font;
        copied.count += 1;
    }
    // The new faces are drawable at once: added to the process registry,
    // never freeing one a live overlay holds (project/fonts.zig).
    if (copied.count > 0) _ = project_fonts.refreshProject(self.allocator, &self.project, self.fonts_held);
    return copied;
}

/// `ensure` over the faces `theme` names, for a hand edit of the theme read
/// back from disk: a failure is a log line, the edit itself stands.
pub fn ensureTheme(self: *Session, theme: *const Theme) void {
    var buffer: [max_theme_names][]const u8 = undefined;
    _ = ensure(self, themeFontNames(theme, &buffer), false) catch |err| {
        log.warn("project.json: a bundled font the theme names was not copied in ({s})", .{@errorName(err)});
    };
}

fn alreadyCopied(copied: *const Copied, font: *const bundled.Font) bool {
    for (copied.slice()) |done| {
        if (done == font) return true;
    }
    return false;
}

fn refuse(name: []const u8, comptime why: []const u8) api.Error {
    log.err("font \"{s}\" " ++ why, .{name});
    return error.InvalidField;
}

/// The file, its licence, the `fonts` entry and the credit, in that order, so
/// an entry never names a file that is not there.
fn copyOne(self: *Session, font: *const bundled.Font) api.Error!void {
    if (!bundled.carried) {
        log.err("font \"{s}\": this build carries no bundled fonts", .{font.name});
        return error.NotSupported;
    }
    var file_buffer: [bundled.max_path_len]u8 = undefined;
    var license_buffer: [bundled.max_path_len]u8 = undefined;
    var folder_buffer: [bundled.max_path_len]u8 = undefined;
    const file_rel = bundled.filePath(&file_buffer, font);
    const license_rel = bundled.licensePath(&license_buffer, font);
    const folder_rel = bundled.folderPath(&folder_buffer, font);

    // A file already at that path is kept only when it is ours, byte for
    // byte: a person's own file is never overwritten.
    if (self.project.exists(file_rel)) {
        const held = self.project.readFile(self.allocator, file_rel, project_fonts.max_font_bytes) catch |err|
            return failWrite(font, file_rel, err);
        defer self.allocator.free(held);
        if (!std.mem.eql(u8, held, font.ttf)) {
            log.err("font \"{s}\": {s} is there and is not zigame's copy; move it, or name it in project.json fonts yourself", .{ font.name, file_rel });
            return error.InvalidField;
        }
    } else {
        self.project.writeFile(file_rel, font.ttf) catch |err| return failWrite(font, file_rel, err);
    }
    self.project.writeFile(license_rel, font.license) catch |err| return failWrite(font, license_rel, err);
    self.project.setFont(self.allocator, font.name, file_rel) catch |err| return failWrite(font, "project.json", err);
    recordCredit(self, font, folder_rel);
    log.info("font \"{s}\": copied into {s} (bundled with zigame, SIL OFL 1.1)", .{ font.name, folder_rel });
}

fn failWrite(font: *const bundled.Font, rel: []const u8, err: anyerror) api.Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    log.err("font \"{s}\": {s} not written ({s})", .{ font.name, rel, @errorName(err) });
    return error.IoFailed;
}

/// One folder record — the file and its licence — unless one already covers
/// the folder. A credit that cannot be written is a log line: the font is in.
fn recordCredit(self: *Session, font: *const bundled.Font, folder_rel: []const u8) void {
    var diag = credits_mod.Diag{};
    var credits = credits_mod.read(self.allocator, &self.project, &diag) catch {
        log.warn("font \"{s}\": credits.json not read ({s}); no credit recorded", .{ font.name, diag.message() });
        return;
    };
    defer credits.deinit();
    if (credits.find(folder_rel) != null) return;
    credits.set(.{
        .path = folder_rel,
        .title = font.name,
        .author = font.designer,
        .source = font.source,
        .license = bundled.license_id,
    }, &diag) catch {
        log.warn("font \"{s}\": credit not recorded ({s})", .{ font.name, diag.message() });
        return;
    };
    credits_mod.write(self.allocator, &self.project, &credits) catch |err| {
        log.warn("font \"{s}\": credits.json not written ({s})", .{ font.name, @errorName(err) });
    };
}

// ─── list_fonts ─────────────────────────────────────────────────────────────

/// `list_fonts`: every face a theme, a style, a `Text` or a `Label` can name —
/// the engine's two, the project's own, then each bundled face the project
/// has no copy of yet. Caller frees with `freeFonts`.
pub fn opListFonts(ctx: *anyopaque, allocator: Allocator) api.Error![]api.FontEntry {
    const self = from(ctx);
    var rows: std.ArrayList(api.FontEntry) = .empty;
    errdefer {
        freeRows(allocator, rows.items);
        rows.deinit(allocator);
    }

    try add(allocator, &rows, try entry(allocator, "sans", "", "the engine's UI face (Geist); every widget's default", .engine));
    try add(allocator, &rows, try entry(allocator, "mono", "", "the engine's monospace face (Geist Mono)", .engine));

    // The project's own, in name order so two answers over one file match.
    if (self.project.manifest().fonts) |table| {
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(allocator);
        var keys = table.map.iterator();
        while (keys.next()) |item| try names.append(allocator, item.key_ptr.*);
        std.mem.sort([]const u8, names.items, {}, lessThan);
        for (names.items) |name| {
            const path = table.map.get(name).?;
            // Bundled only when it is zigame's copy: a project's own file
            // under a bundled name is the project's (it won; nothing was copied).
            var buffer: [bundled.max_path_len]u8 = undefined;
            const font = if (bundled.find(name)) |found|
                (if (std.mem.eql(u8, path, bundled.filePath(&buffer, found))) found else null)
            else
                null;
            try add(allocator, &rows, try entry(
                allocator,
                name,
                path,
                if (font) |found| found.look else "",
                if (font != null) .bundled else .project,
            ));
        }
    }
    for (bundled.all) |*font| {
        if (self.project.manifest().fontPath(font.name) != null) continue;
        try add(allocator, &rows, try entry(allocator, font.name, "", font.look, .bundled));
    }
    return rows.toOwnedSlice(allocator);
}

/// Append a row, or free it: room is made before the row is.
fn add(allocator: Allocator, rows: *std.ArrayList(api.FontEntry), row: api.FontEntry) Allocator.Error!void {
    rows.ensureUnusedCapacity(allocator, 1) catch |err| {
        freeRows(allocator, &.{row});
        return err;
    };
    rows.appendAssumeCapacity(row);
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn entry(allocator: Allocator, name: []const u8, path: []const u8, look: []const u8, kind: api.FontEntry.Kind) Allocator.Error!api.FontEntry {
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const owned_path = try allocator.dupe(u8, path);
    errdefer allocator.free(owned_path);
    return .{ .name = owned_name, .path = owned_path, .look = try allocator.dupe(u8, look), .kind = kind };
}

fn freeRows(allocator: Allocator, rows: []const api.FontEntry) void {
    for (rows) |row| {
        allocator.free(row.name);
        allocator.free(row.path);
        allocator.free(row.look);
    }
}

/// Free a `list_fonts` answer.
pub fn freeFonts(allocator: Allocator, rows: []const api.FontEntry) void {
    freeRows(allocator, rows);
    if (rows.len != 0) allocator.free(rows);
}

test {
    _ = @import("bundled_font_ops_tests.zig");
}
