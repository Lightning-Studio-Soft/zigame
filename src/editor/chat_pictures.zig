//! **Pictures side by side in the chat.** What a turn's calls brought back
//! (`conversation.Screenshot`, one entry each) is one strip as long as nothing
//! else stands between (`chat_runs.stripAt`), and so are the images a reply
//! shows one after another (`ds.chat.markdown`): tiles of one height in rows
//! that wrap to the pane, each with a few words under it. A click enlarges one
//! in the document sheet, and the arrow keys go through the chat's pictures.
//!
//! The words are what tells one frame from the next: the line the tool wrote
//! for the picture, else the name the agent gave its file and the frame it
//! shows (`shortCaption`).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const picture_codec = @import("../image/picture.zig");
const conversation = @import("conversation.zig");
const chat_activity = @import("chat_activity.zig");
const chat_documents = @import("chat_documents.zig");
const chat_images = @import("chat_images.zig");
const chat_links = @import("chat_links.zig");
const chat_runs = @import("chat_runs.zig");
const document_sheet = @import("document_sheet.zig");
const chat_pane = @import("chat_pane.zig");
const ChatPane = chat_pane.ChatPane;

// ─── The strip ───────────────────────────────────────────────────────────

/// Draw the pictures of `strip`, `room` logical px wide, in the row of its
/// first. A click opens the one it is on.
pub fn drawStrip(self: *ChatPane, strip: chat_runs.Run, room: f32) void {
    const arena = dvui.currentWindow().arena();
    const pictures = tiles(self, arena, strip) catch return;
    const picked = ds.chat.pictureStrip(@src(), pictures).room(room).idExtra(strip.first).draw() orelse return;
    var index = strip.first;
    for (0..picked) |_| index = self.runs.next(strip, index) orelse return;
    self.queue(.{ .screenshot = index });
}

/// How tall `strip` is in a column `room` wide, before it is drawn.
pub fn stripHeight(self: *ChatPane, strip: chat_runs.Run, room: f32) f32 {
    const pictures = tiles(self, dvui.currentWindow().arena(), strip) catch return 0;
    return ds.chat.pictureStrip(@src(), pictures).room(room).height();
}

fn tiles(self: *ChatPane, arena: std.mem.Allocator, strip: chat_runs.Run) ![]const ds.chat.StripPicture {
    const entries = self.convo.entries.items;
    const pictures = try arena.alloc(ds.chat.StripPicture, strip.count);
    const whole = chat_activity.reduced(self);
    var index = strip.first;
    for (pictures, 1..) |*picture, number| {
        const shot = &entries[index].screenshot;
        const words = shortCaption(shot);
        picture.* = .{
            .image = shot.image,
            .caption = if (words.len > 0) words else try std.fmt.allocPrint(arena, "Picture {d}", .{number}),
            .hint = title(shot),
            // Each fades in as it arrives, the strip's first with its row.
            .alpha = if (whole or index == strip.first) 1 else self.motion.fades.alpha(index, self.motion.now),
        };
        index = self.runs.next(strip, index) orelse break;
    }
    return pictures;
}

/// How tall a picture on its own is in a column `room` wide, about: the card's
/// picture and its caption's first line.
pub fn cardHeight(shot: *const conversation.Screenshot, room: f32) f32 {
    const theme = ds.tokens.current;
    const picture: f32 = switch (shot.image.kind) {
        .image => |source| ds.imageFitWidth(ds.imageNaturalSize(source) catch .{ .w = 320, .h = 180 }, chat_documents.cardWidth(room)).h,
        else => theme.icon_lg,
    };
    return picture + @as(f32, @floatFromInt(theme.font_size_sm)) * 1.5 + theme.space_sm;
}

// ─── The words under a picture ───────────────────────────────────────────

/// The few words under `shot` in a strip: its label, else its file's name
/// without folder and ending; "" for a file named by a number alone.
pub fn shortCaption(shot: *const conversation.Screenshot) []const u8 {
    return if (shot.label.len > 0) shot.label else fileWords(shot.caption);
}

/// All there is to say of `shot`, on its card, in its tooltip and over it when it
/// is enlarged: its file, else its label rather than the name of the tool.
pub fn title(shot: *const conversation.Screenshot) []const u8 {
    return if (shot.label.len > 0 and !picture_codec.isPicturePath(shot.caption)) shot.label else shot.caption;
}

fn fileWords(caption: []const u8) []const u8 {
    if (!picture_codec.isPicturePath(caption)) return caption;
    const name = std.fs.path.stem(caption);
    for (name) |letter| {
        if (!std.ascii.isDigit(letter) and letter != '-' and letter != '_') return name;
    }
    return "";
}

/// The label of a picture a tool brought, in the conversation's arena. `line`
/// is the text the tool wrote right before the picture ("2 jump, frame 60:
/// .zigame/looks/2.png": the words without the file); without one, what the
/// result (`content`) and the file's name (`caption`) say: "corner, frame 340".
pub fn label(self: *ChatPane, caption: []const u8, line: []const u8, content: []const u8) []const u8 {
    if (line.len > 0) return self.convo.ownDrawable(withoutPath(line)) catch "";
    const name = fileWords(caption);
    const frame = shownFrame(self.allocator, content) orelse return "";
    return (if (name.len > 0 and picture_codec.isPicturePath(caption))
        self.convo.ownFmt("{s}, frame {d}", .{ name, frame })
    else
        self.convo.ownFmt("Frame {d}", .{frame})) catch "";
}

/// `line` without the file it names at its end.
pub fn withoutPath(line: []const u8) []const u8 {
    const at = std.mem.findLast(u8, line, ": ") orelse return line;
    const path = std.mem.trim(u8, line[at + 2 ..], " ");
    if (at == 0 or !picture_codec.isPicturePath(path)) return line;
    return line[0..at];
}

/// The simulation frame an engine tool's answer says its picture shows.
fn shownFrame(allocator: std.mem.Allocator, content: []const u8) ?u64 {
    const Answer = struct { frame: ?u64 = null };
    const parsed = std.json.parseFromSlice(Answer, allocator, chat_documents.resultText(content), .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    return parsed.value.frame;
}

// ─── What a tool brought ─────────────────────────────────────────────────

/// One picture of a tool's result: `line` is the text the tool wrote before
/// it, `caption` what the call is about when there is none (its file, its
/// name), and `content` the result's text.
pub fn noteResult(self: *ChatPane, caption: []const u8, line: []const u8, content: []const u8, image: []const u8) void {
    const words = label(self, caption, line, content);
    const whole = if (line.len > 0) self.convo.ownDrawable(line) catch caption else caption;
    chat_documents.notePicture(self, whole, words, image);
}

/// The pictures a result only names, one a line, its words then its file
/// ("2 jump, frame 60: .zigame/looks/2.png").
pub fn noteNamedFiles(self: *ChatPane, content: []const u8) void {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const words = withoutPath(line);
        if (words.len == line.len) continue;
        var buffer: [chat_links.max_path_bytes]u8 = undefined;
        const rel = pictureFile(self, &buffer, std.mem.trim(u8, line[words.len + 2 ..], " ")) orelse continue;
        chat_documents.notePictureFile(self, self.convo.ownDrawable(line) catch continue, label(self, "", line, ""), rel);
    }
}

// ─── The pictures a reply shows ──────────────────────────────────────────

/// The project's pictures the chat's replies name (`![…](…)`), decoded once
/// each and shrunk as a tool's are.
pub const ReplyPictures = struct {
    kept: std.StringHashMapUnmanaged(?chat_images.Picture) = .empty,
    /// How many entries the chat had on the last pass.
    entries: usize = 0,

    /// More than this are not shown.
    const most = 128;

    pub fn deinit(self: *ReplyPictures, allocator: std.mem.Allocator) void {
        self.forget(allocator, null);
        self.kept.deinit(allocator);
    }

    /// Once a pass: a file that was not there may be, now that the chat has
    /// gone on; a chat that was cleared shows none of them.
    pub fn follow(self: *ReplyPictures, pane: *ChatPane) void {
        const count = pane.convo.entries.items.len;
        if (count == self.entries) return;
        if (count < self.entries) self.forget(pane.allocator, &pane.convo);
        self.entries = count;
        var missing = self.kept.iterator();
        while (missing.next()) |one| {
            if (one.value_ptr.* != null) continue;
            const key = one.key_ptr.*;
            self.kept.removeByPtr(one.key_ptr);
            pane.allocator.free(key);
            // The table changed under the iterator: the rest on the next pass
            // that adds an entry.
            break;
        }
    }

    fn forget(self: *ReplyPictures, allocator: std.mem.Allocator, convo: ?*conversation.Conversation) void {
        var all = self.kept.iterator();
        while (all.next()) |one| {
            allocator.free(one.key_ptr.*);
            if (one.value_ptr.*) |*picture| {
                if (convo) |chat| chat.queueTextureInvalidation(sourceOf(picture.*));
                picture.deinit(allocator);
            }
        }
        self.kept.clearRetainingCapacity();
    }

    fn find(self: *ReplyPictures, pane: *ChatPane, target: []const u8) ?dvui.ImageSource {
        if (self.kept.get(target)) |known| return if (known) |picture| sourceOf(picture) else null;
        if (self.kept.count() >= most) return null;
        const key = pane.allocator.dupe(u8, target) catch return null;
        const picture = load(pane, target);
        self.kept.put(pane.allocator, key, picture) catch {
            pane.allocator.free(key);
            if (picture) |*found| @constCast(found).deinit(pane.allocator);
            return null;
        };
        return if (picture) |found| sourceOf(found) else null;
    }

    fn load(pane: *ChatPane, target: []const u8) ?chat_images.Picture {
        var buffer: [chat_links.max_path_bytes]u8 = undefined;
        const rel = pictureFile(pane, &buffer, target) orelse return null;
        const bytes = pane.session.project.readFile(pane.allocator, rel, chat_images.max_png_bytes) catch return null;
        defer pane.allocator.free(bytes);
        var whole = chat_images.decode(pane.allocator, bytes) catch return null;
        defer whole.deinit(pane.allocator);
        return chat_images.thumbnail(pane.allocator, whole, chat_images.max_thumbnail_side) catch null;
    }

    fn sourceOf(picture: chat_images.Picture) dvui.ImageSource {
        return .{ .pixels = .{ .rgba = picture.rgba, .width = picture.width, .height = picture.height } };
    }
};

/// The project's picture file a reply's image names, or null (a web address, a
/// file outside the project or not there, another kind of file).
fn pictureFile(pane: *ChatPane, buffer: *[chat_links.max_path_bytes]u8, target: []const u8) ?[]const u8 {
    if (!picture_codec.isPicturePath(target)) return null;
    var cache: chat_links.Cache = .{};
    const links: chat_links.Links = .{ .project = &pane.session.project, .cache = &cache };
    return links.target(buffer, target);
}

/// What `ds.chat.message(…).images` asks for a reply's pictures.
pub fn resolver(self: *ChatPane) ds.chat.ImageResolver {
    return .{ .context = self, .resolve = resolve };
}

fn resolve(context: *const anyopaque, target: []const u8) ?dvui.ImageSource {
    const self: *ChatPane = @ptrCast(@alignCast(@constCast(context)));
    return self.reply_pictures.find(self, target);
}

// ─── From one picture to the next ────────────────────────────────────────

/// One picture of the chat: a tool's (`nth` 0), or a reply's `nth` image.
const Shown = struct { entry: usize, nth: usize = 0 };

/// Every picture of the chat in order. A reply's image whose file is not there
/// is none.
const Iterator = struct {
    pane: *ChatPane,
    entry: usize = 0,
    nth: usize = 0,
    blocks: ?ds.chat.MarkdownBlocks = null,
    /// The target of the reply's image `next` answered last.
    target: []const u8 = "",

    fn next(self: *Iterator) ?Shown {
        const entries = self.pane.convo.entries.items;
        while (self.entry < entries.len) {
            if (self.blocks) |*blocks| {
                while (blocks.next()) |block| {
                    if (block.kind != .image) continue;
                    var buffer: [chat_links.max_path_bytes]u8 = undefined;
                    if (pictureFile(self.pane, &buffer, block.url) == null) continue;
                    defer self.nth += 1;
                    self.target = block.url;
                    return .{ .entry = self.entry, .nth = self.nth };
                }
                self.blocks = null;
                self.entry += 1;
                continue;
            }
            switch (entries[self.entry]) {
                .screenshot => |shot| {
                    self.target = shot.caption;
                    defer self.entry += 1;
                    return .{ .entry = self.entry };
                },
                .assistant => |*assistant| if (std.mem.find(u8, assistant.shown(), "![") != null) {
                    self.blocks = .init(assistant.shown());
                    self.nth = 0;
                    continue;
                },
                else => {},
            }
            self.entry += 1;
        }
        return null;
    }
};

/// Where the picture `entry` and `nth` name is among the chat's.
fn placeOf(self: *ChatPane, which: Shown) ?document_sheet.Place {
    var all: Iterator = .{ .pane = self };
    var place: document_sheet.Place = .{ .entry = which.entry, .nth = which.nth, .number = 0, .count = 0 };
    while (all.next()) |one| {
        place.count += 1;
        if (one.entry == which.entry and one.nth == which.nth) place.number = place.count;
    }
    return if (place.number > 0) place else null;
}

/// Note on the open sheet which of the chat's pictures it shows, so that the
/// arrows go on from it: entry `entry`'s, or (null) the newest one `path` names.
pub fn notePlace(self: *ChatPane, entry: ?usize, path: []const u8) void {
    const sheet = if (self.document) |*open| open else return;
    if (sheet.kind != .picture) return;
    if (entry) |index| {
        sheet.place = placeOf(self, .{ .entry = index });
        return;
    }
    var all: Iterator = .{ .pane = self };
    var found: ?Shown = null;
    while (all.next()) |one| {
        if (std.mem.eql(u8, all.target, path)) found = one;
    }
    if (found) |which| sheet.place = placeOf(self, which);
}

/// Show the picture `by` further on (-1: the one before) in the open sheet.
/// At either end nothing changes.
pub fn step(self: *ChatPane, by: i2) void {
    const place = if (self.document) |*sheet| sheet.place orelse return else return;
    const number = if (by < 0) place.number - 1 else place.number + 1;
    if (number < 1 or number > place.count) return;
    var all: Iterator = .{ .pane = self };
    var at: usize = 0;
    while (all.next()) |one| {
        at += 1;
        if (at != number) continue;
        if (self.convo.entries.items[one.entry] == .screenshot) {
            chat_documents.openScreenshot(self, one.entry);
        } else {
            // Copied: opening may add a line to the chat the target lies in.
            const target = self.convo.own(all.target) catch return;
            chat_documents.openDocument(self, target);
        }
        if (self.document) |*sheet| {
            if (sheet.kind == .picture) sheet.place = .{ .entry = one.entry, .nth = one.nth, .number = number, .count = place.count };
        }
        return;
    }
}

test {
    _ = @import("chat_pictures_tests.zig");
}
