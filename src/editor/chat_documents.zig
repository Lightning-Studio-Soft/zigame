//! The chat pane's half of **files and pictures in the chat**:
//! the path a tool card links to, the
//! picture a tool result carried, and the document sheet they open
//! (`document_sheet.zig`) — opened, drawn over the column, closed by Esc or
//! its button, and the keyboard handed back when it goes.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const chat_links = @import("chat_links.zig");
const chat_images = @import("chat_images.zig");
const chat_pictures = @import("chat_pictures.zig");
const chat_log = @import("chat_log.zig");
const tour_steps = @import("tour_steps.zig");
const features = @import("../project/features.zig");
const document_sheet = @import("document_sheet.zig");
const log = @import("../util/log.zig").scoped(.chat);
const chat_pane = @import("chat_pane.zig");
const ChatPane = chat_pane.ChatPane;
const Followup = chat_pane.Followup;

/// What the chat says when a path outside the project is asked for.
pub const outside_note = "is outside the project — only the project's own files open here";

/// **Open a project file in the document sheet.** `path` is absolute or
/// project-relative; one outside the project is refused in a line and
/// nothing is read. Any other sheet over the column closes first.
pub fn openDocument(self: *ChatPane, path: []const u8) void {
    const sheet = document_sheet.Sheet.openFile(self.allocator, &self.session.project, path) catch |err| {
        switch (err) {
            error.PathEscapesProject => self.convo.appendSystemFmt("{s} {s}", .{ path, outside_note }) catch {},
            else => {
                log.err("document not opened: {s}", .{@errorName(err)});
                self.convo.appendSystemFmt("{s} could not be opened ({s})", .{ path, @errorName(err) }) catch {};
            },
        }
        return;
    };
    show(self, sheet);
}

/// **Enlarge the picture card at `index`** in the document sheet, at its full
/// size (decoded again from the file the agent saw).
pub fn openScreenshot(self: *ChatPane, index: usize) void {
    if (index >= self.convo.entries.items.len) return;
    const shot = switch (self.convo.entries.items[index]) {
        .screenshot => |value| value,
        else => return,
    };
    const sheet = document_sheet.Sheet.openPicture(self.allocator, &self.session.project, .{
        .caption = chat_pictures.title(&shot),
        .png = shot.png,
        .source = shot.image,
    }) catch |err| {
        log.err("picture not opened: {s}", .{@errorName(err)});
        return;
    };
    show(self, sheet);
    chat_pictures.notePlace(self, index, "");
}

fn show(self: *ChatPane, sheet: document_sheet.Sheet) void {
    closeDocument(self);
    self.closeScriptSheet();
    self.sheet = null;
    self.document = sheet;
}

/// Close the document sheet (the keyboard goes back to the column on the
/// next frame, `ChatPane.draw`).
pub fn closeDocument(self: *ChatPane) void {
    if (self.document) |*sheet| {
        sheet.collectTextureKeys(&self.convo.stale_textures, self.convo.allocator);
        sheet.deinit();
    }
    self.document = null;
}

/// Esc closes the document sheet — taken before any widget of the pane
/// draws, as the history sheet's is (`consumeSheetKeys`). The mention popup
/// and the history sheet answer Esc first.
/// The arrow keys show the chat's picture before and after an open one, while
/// the sheet has the keyboard (a game in the preview keeps its own arrows).
pub fn consumeDocumentKeys(self: *ChatPane) void {
    if (self.document == null or self.sheet != null or self.mention != null or self.script_sheet != null) return;
    for (dvui.events()) |*event| {
        if (event.handled or event.evt != .key) continue;
        const key = event.evt.key;
        if (key.action == .up) continue;
        switch (key.code) {
            .escape => if (key.action == .down) {
                event.handled = true;
                closeDocument(self);
                return;
            },
            .left, .right => {
                const sheet = self.document.?;
                if (sheet.place == null or key.mod.control() or key.mod.alt() or key.mod.command()) continue;
                if (sheet.subwindow == null or dvui.focusedSubwindowId() != sheet.subwindow.?) continue;
                event.handled = true;
                chat_pictures.step(self, if (key.code == .left) -1 else 1);
            },
            else => {},
        }
    }
}

/// The pane's own clicks on paths, pictures and the sheet: done here in
/// either mode (no agent is involved). True when `followup` was one.
pub fn applyDocument(self: *ChatPane, followup: Followup) bool {
    switch (followup) {
        .open_document => |path| if (!showFeature(self, path)) {
            openDocument(self, path);
            chat_pictures.notePlace(self, null, path);
        },
        .screenshot => |index| openScreenshot(self, index),
        .document_action => |action| switch (action) {
            .none => {},
            .close => closeDocument(self),
            .previous => chat_pictures.step(self, -1),
            .next => chat_pictures.step(self, 1),
            .open => |target| openLink(self, target),
        },
        else => return false,
    }
    return true;
}

/// **A link to a place of zigame**, as an answer of the agent writes it:
/// `[Connect Tripo](zigame:show/tripo)` shows that feature where it is
/// (`tour.zig`), and `features.list_link` opens the sheet that lists them all.
/// Only the list's own keys go anywhere: any other says so, and nothing opens.
/// True when `target` was one.
fn showFeature(self: *ChatPane, target: []const u8) bool {
    if (!std.mem.startsWith(u8, target, features.link_scheme)) return false;
    if (std.mem.eql(u8, target, features.list_link)) {
        self.sheet_request = .{ .which = .features };
        return true;
    }
    const found = if (std.mem.startsWith(u8, target, features.show_link)) tour_steps.find(target[features.show_link.len..]) else null;
    if (found) |feature| {
        self.tour_requested = .{ .feature = feature };
        return true;
    }
    self.convo.appendSystemFmt("{s} leads nowhere. /features lists what zigame can show.", .{chat_pane.clipBytes(target, 60)}) catch {};
    return true;
}

/// A link clicked inside the open document: a file of the project (from the
/// document's folder first) opens in its place; a web address goes on the
/// clipboard, since the chat opens no browser on its own.
fn openLink(self: *ChatPane, target: []const u8) void {
    if (showFeature(self, target)) return;
    const folder = if (self.document) |*sheet| chat_links.folderOf(sheet.path) else "";
    var cache: chat_links.Cache = .{};
    const links: chat_links.Links = .{ .project = &self.session.project, .cache = &cache, .folder = folder };
    var buffer: [chat_links.max_path_bytes]u8 = undefined;
    if (links.target(&buffer, target)) |rel| return openDocument(self, rel);
    if (std.mem.find(u8, target, "://") != null) {
        dvui.clipboardTextSet(target);
        self.convo.appendSystemFmt("copied the link {s}", .{target}) catch {};
        return;
    }
    self.convo.appendSystemFmt("{s} is not a file of the project", .{target}) catch {};
}

/// Draw the open document over the column (`ChatPane.draw`, after the
/// column, inside the glass bracket). Answers by queueing a followup.
pub fn drawDocument(self: *ChatPane, column_rect: dvui.Rect.Physical, scene: ds.GlassSceneHandle) void {
    const sheet = if (self.document) |*value| value else return;
    const column_window = dvui.subwindowCurrentId();
    const action = document_sheet.draw(sheet, column_rect, scene);
    if (action != .none) self.queue(.{ .document_action = action });
    if (dvui.focusedSubwindowId() != column_window) self.sheet_subwindow = column_window;
}

// ─── What the fold learns from a tool ────────────────────────────────────

/// The project file a tool's input names (`file_path`, `path`,
/// `notebook_path`), project-relative in the conversation's arena; "" when
/// it names none inside the project. The file need not exist yet: a Write's
/// card links to what it is about to write.
pub fn toolPath(self: *ChatPane, input_json: []const u8) []const u8 {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), input_json, .{}) catch return "";
    if (root != .object) return "";
    for ([_][]const u8{ "file_path", "path", "notebook_path" }) |key| {
        const value = root.object.get(key) orelse continue;
        if (value != .string) continue;
        var buffer: [chat_links.max_path_bytes]u8 = undefined;
        const rel = chat_links.projectRelative(&buffer, self.session.project.root, value.string) orelse return "";
        return self.convo.own(rel) catch "";
    }
    return "";
}

/// The project file an engine tool's result names in its `path` (a
/// screenshot's PNG, a saved file), when it exists — "" otherwise.
pub fn resultPath(self: *ChatPane, content: []const u8) []const u8 {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), resultText(content), .{}) catch return "";
    if (root != .object) return "";
    const value = root.object.get("path") orelse return "";
    if (value != .string) return "";
    var buffer: [chat_links.max_path_bytes]u8 = undefined;
    const rel = chat_links.projectRelative(&buffer, self.session.project.root, value.string) orelse return "";
    if (!chat_links.isProjectFile(&self.session.project, rel)) return "";
    return self.convo.own(rel) catch "";
}

/// A result's own text without the `[image]` lines the stream writes for
/// its other blocks (`agent/stream.zig`): a screenshot's result is its JSON
/// then `[image]`, and only the JSON parses.
pub fn resultText(content: []const u8) []const u8 {
    var text = std.mem.trim(u8, content, " \t\r\n");
    while (std.mem.findScalarLast(u8, text, '\n')) |newline| {
        const line = std.mem.trim(u8, text[newline + 1 ..], " \t\r");
        if (line.len < 2 or line[0] != '[' or line[line.len - 1] != ']') break;
        if (std.mem.findAny(u8, line[1 .. line.len - 1], "[]{}\" ") != null) break;
        text = std.mem.trimEnd(u8, text[0..newline], " \t\r\n");
    }
    return text;
}

/// **A picture the agent saw, as a card**: `png` (a PNG file's bytes) is
/// decoded with the engine's decoder, shrunk to a thumbnail the card shows
/// at its natural size, and kept so a click shows it whole. A picture the
/// decoder refuses leaves no card (the tool card's details still say
/// "[image]"). `label` is the few words under it in a strip.
pub fn notePicture(self: *ChatPane, caption: []const u8, label: []const u8, png: []const u8) void {
    var full = chat_images.decode(self.allocator, png) catch |err| {
        log.warn("a tool result's picture was not shown: {s}", .{@errorName(err)});
        return;
    };
    defer full.deinit(self.allocator);
    const arena = self.convo.arena.allocator();
    const thumb = chat_images.thumbnail(arena, full, chat_images.max_thumbnail_side) catch return;
    const kept = self.convo.own(png) catch return;
    self.convo.append(.{ .screenshot = .{
        .caption = caption,
        .label = label,
        .image = ds.Source.pixels(thumb.rgba, thumb.width, thumb.height),
        .png = kept,
        .kept = chat_log.keepPicture(arena, self.allocator, &self.session.project, thumb),
    } }) catch {};
}

/// A picture a result named by path instead of carrying it (Codex's MCP
/// results arrive as text): the project's PNG at `rel`, as a card.
pub fn notePictureFile(self: *ChatPane, caption: []const u8, label: []const u8, rel: []const u8) void {
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(rel), ".png")) return;
    const bytes = self.session.project.readFile(self.allocator, rel, chat_images.max_png_bytes) catch return;
    defer self.allocator.free(bytes);
    notePicture(self, caption, label, bytes);
}

/// How wide a picture card may be in a row `room` logical pixels wide: the card's own cap, or
/// the row it sits in when that is narrower (a thumbnail never overflows).
pub fn cardWidth(room: f32) f32 {
    const cap: f32 = 420;
    return if (room > 0) @min(cap, room) else cap;
}
