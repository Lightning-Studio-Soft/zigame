//! Settings → Privacy (docs/PRIVACY.md): the opt-in crash report, and the
//! folders this person trusted on the trust card, each with Remove.
//!
//! The crash report is off unless turned on here. On, a crash writes one file
//! on this computer (the message, the stack, the engine version and the OS,
//! nothing from the project) and nothing is ever sent. The switch goes to
//! `editor.json`; the frame loop hands it to `crash_report.setEnabled`.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const chrome = @import("theme_dvui.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");
const rows = @import("settings_rows.zig");
const catalog = @import("settings_catalog.zig");
const settings = @import("settings.zig");
const trusted_projects = @import("trusted_projects.zig");
const blocking_io = @import("../util/blocking_io.zig");
const log = @import("../util/log.zig").scoped(.trust);

const Allocator = std.mem.Allocator;

/// The crash-report switch's cell.
pub const crash_reports_tag = "settings-crash-reports";
/// The search over the trusted projects, and its clear button.
pub const search_tag = "settings-trusted-search";
pub const search_clear_tag = "settings-trusted-search-clear";
/// Most trusted rows drawn; the rest are counted, and the search finds them.
pub const max_trusted_rows: usize = 8;
/// Each trusted row's Remove button, by row.
pub const trusted_remove_tags = blk: {
    var tags: [max_trusted_rows][]const u8 = undefined;
    for (&tags, 0..) |*tag, index| tag.* = std.fmt.comptimePrint("settings-trusted-remove-{d}", .{index});
    break :blk tags;
};

pub const Outcome = union(enum) {
    none,
    /// The crash-report switch changed.
    preference,
    /// This folder's name is no longer trusted.
    removed: []const u8,
};

pub const Page = struct {
    scroll: dvui.ScrollInfo = .{},
    /// This user's list, read when the sheet opens — never on the draw path —
    /// and written by Remove.
    trusted: ?trusted_projects.List = null,
    /// Where that list lives; resolved when the sheet opens.
    file: ?[]u8 = null,
    /// The list's file instead of this user's own — how a test gives the sheet
    /// a list of its own (`trusted_projects.filePath` is null in a test build).
    file_override: ?[]const u8 = null,
    removed_name: [160]u8 = @splat(0),
    /// The last Remove could not be written, and the folder is still trusted.
    refused: bool = false,
    /// It does not ask for the keyboard: the arrow keys go through Settings' pages.
    search: search_field.Search = .{ .opening = false },

    pub fn show(self: *Page, allocator: Allocator) void {
        self.deinit(allocator);
        self.search = .{ .opening = false };
        self.refused = false;
        self.file = if (self.file_override) |file| allocator.dupe(u8, file) catch null else trusted_projects.filePath(allocator);
        const file = self.file orelse return;
        self.trusted = trusted_projects.loadFile(allocator, blocking_io.io(), file);
    }

    pub fn deinit(self: *Page, allocator: Allocator) void {
        if (self.trusted) |*list| list.deinit();
        self.trusted = null;
        if (self.file) |file| allocator.free(file);
        self.file = null;
    }

    pub fn draw(self: *Page, allocator: Allocator, current: *settings.Settings, height: f32) Outcome {
        var outcome: Outcome = .none;
        const body = rows.body(@src(), &self.scroll, height, "privacy.viewport");
        defer body.end();
        {
            var card = rows.card(@src(), 0, "Crash reports");
            defer card.end();
            if (card.toggle(@src(), .crash_reports, crash_reports_tag, &current.crash_reports)) outcome = .preference;
        }
        if (self.drawTrusted(allocator)) |name| outcome = .{ .removed = name };
        return outcome;
    }

    /// Every trusted folder, with Remove, which makes the card ask again the
    /// next time that folder opens. Answers the name of one removed.
    fn drawTrusted(self: *Page, allocator: Allocator) ?[]const u8 {
        const info = catalog.Setting.trusted_projects.info();
        var card = rows.card(@src(), 1, info.name);
        defer card.end();
        card.setting = .trusted_projects;
        const list = if (self.trusted) |*live| live else {
            card.note(@src(), 0, "This computer keeps no list, so every project asks each time it opens.", chrome.onGlass(.weak), null);
            return null;
        };
        if (list.items().len == 0) {
            card.note(@src(), 1, "None yet. The chat asks the first time a folder opens, and a yes is kept here.", chrome.onGlass(.weak), null);
            return null;
        }
        card.note(@src(), 2, info.help, chrome.onGlass(.weak), null);
        if (list_find.needed(list.items().len)) {
            const group = card.open(@src(), 0x5000);
            defer group.deinit();
            self.search.draw(@src(), list.items().len, .{ .tag = search_tag, .clear_tag = search_clear_tag, .placeholder = "Search trusted projects" });
        } else _ = self.search.clear();
        const query = self.search.text();
        var left = list_find.order(query, trusted_projects.Entry, list.items(), entryOf);
        const count = left.count();
        if (count == 0) search_field.nothing(@src(), "trusted project", query);
        var removed: ?usize = null;
        for (trusted_remove_tags) |remove_tag| {
            const index = left.next() orelse break;
            const entry = list.items()[index];
            var buffer: [600]u8 = undefined;
            // A folder's path gives way to its button, cut with "…"; its name
            // comes first, so a long one keeps it.
            var line = card.rowAt(@src(), index, null, .{ .name = trustedRowText(&buffer, entry.path), .name_is_path = true });
            defer line.end();
            if (ds.button(@src(), "Remove").size(.sm).variant(.outlined).tag(remove_tag).draw()) removed = index;
        }
        if (count > max_trusted_rows) {
            var buffer: [80]u8 = undefined;
            const unseen = count - max_trusted_rows;
            const words = if (list_find.needed(list.items().len)) std.fmt.bufPrint(&buffer, "and {d} more: type a name above to find one", .{unseen}) else std.fmt.bufPrint(&buffer, "and {d} more", .{unseen});
            card.note(@src(), 3, words catch "and more", chrome.onGlass(.weak), null);
        }
        if (self.refused) card.note(@src(), 4, "Not removed, and still trusted: the list could not be written. Try again in a moment.", ds.tokens.current.destructive, null);
        const index = removed orelse return null;
        const path = list.items()[index].path;
        const name = std.fs.path.basename(path);
        const kept = self.removed_name[0..@min(name.len, self.removed_name.len)];
        @memcpy(kept, name[0..kept.len]);
        // Out of the file as it is now: another window may have trusted a
        // folder since this page was opened.
        self.refused = false;
        if (self.file) |file| _ = trusted_projects.forget(allocator, blocking_io.io(), file, path) catch |err| {
            log.warn("{s} not written ({s}); {s} is still trusted", .{ file, @errorName(err), path });
            self.refused = true;
            return null;
        };
        _ = list.remove(path);
        return kept;
    }
};

/// What the search reads of a trusted project.
fn entryOf(entry: *const trusted_projects.Entry) list_find.Entry {
    return .{ .name = std.fs.path.basename(entry.path), .place = entry.path };
}

/// A trusted row's words: the folder's name, then the folder it is in, so a
/// long path cut at the row's end keeps the name (`D:\games\Fox Game` reads
/// "Fox Game · D:\games").
fn trustedRowText(buffer: []u8, path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    const cut = std.mem.lastIndexOfAny(u8, trimmed, "/\\") orelse return path;
    const name = trimmed[cut + 1 ..];
    if (name.len == 0) return path;
    const parent = if (cut == 0) trimmed[0..1] else trimmed[0..cut];
    return std.fmt.bufPrint(buffer, "{s} · {s}", .{ name, parent }) catch path;
}
