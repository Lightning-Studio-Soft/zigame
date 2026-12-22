//! **The document sheet** ("everything else opens as a temporary sheet in the chat
//! column"): a project file the agent wrote or named, or a picture it saw,
//! over the chat column — Markdown rendered (headings, lists, tables, links,
//! pictures by project-relative path), any other text plain with line
//! numbers, a picture fitted to the sheet and never drawn past its own size.
//!
//! Read-only, like the script view: the file is the agent's and the person's
//! editor's to change. Only the project's own files open: the path is made
//! project-relative (`chat_links.projectRelative`) and read through
//! `Project.resolve`, so a path that climbs out is refused before anything
//! is read (`error.PathEscapesProject`).
const std = @import("std");
const picture_codec = @import("../image/picture.zig");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chat_links = @import("chat_links.zig");
const chat_images = @import("chat_images.zig");
const Project = @import("../project/project.zig").Project;

/// The sheet's close button.
pub const close_tag = "document-sheet-close";
/// The buttons to the chat's picture before and after an open one, and the
/// words that say which it is.
pub const previous_tag = "document-sheet-previous";
pub const next_tag = "document-sheet-next";
pub const place_tag = "document-sheet-place";
/// The sheet's body (the scrolling page, or the picture's frame).
pub const viewport_tag = "document-sheet-viewport";
/// The picture, when the sheet shows one.
pub const picture_tag = "document-sheet-picture";

/// Largest text file the sheet reads.
pub const max_file_bytes: usize = 1024 * 1024;
/// Most lines a plain text file lists; the rest is named, not drawn.
pub const max_listed_lines: usize = 500;
/// Most pictures one Markdown document shows (each decoded once).
pub const max_pictures: usize = 16;
/// Widest the sheet grows in a wide chat column.
const sheet_max_width: f32 = 760;
/// Columns a tab stands for in a listing.
const tab_width = 4;

/// What the sheet shows.
pub const Kind = enum { markdown, text, picture, unreadable };

/// What a click on the sheet asked for; the chat pane does it after the frame.
pub const Action = union(enum) {
    none,
    close,
    /// A link in the document: its target as written (a path, or a web
    /// address), borrowed from the sheet until the pane copies it.
    open: []const u8,
    /// The chat's picture before this one, and after it.
    previous,
    next,
};

/// Which of the chat's pictures an open one is (`chat_pictures.zig`): entry
/// `entry`'s (a reply's `nth`), the `number`th of `count`.
pub const Place = struct { entry: usize, nth: usize = 0, number: usize, count: usize };

/// One open document.
pub const Sheet = struct {
    allocator: std.mem.Allocator,
    /// Owns the title, the path, the text and its lines.
    arena: std.heap.ArenaAllocator,
    /// The header's words: the project-relative path, or a picture's caption.
    title: []const u8,
    /// Project-relative, `/` separators ("" for a picture with no file).
    path: []const u8,
    kind: Kind,
    /// A Markdown file's source.
    text: []const u8 = "",
    /// A text file's lines (tabs expanded), at most `max_listed_lines`.
    lines: []const []const u8 = &.{},
    /// How many lines the file has in all.
    line_count: usize = 0,
    /// Where an open picture is among the chat's, when the chat shows it: the
    /// arrows go on from there.
    place: ?Place = null,
    /// The sheet's own window, once drawn: the arrow keys are its own only
    /// while it has the keyboard.
    subwindow: ?dvui.Id = null,
    /// A decoded picture the sheet owns (with `allocator`).
    picture: ?chat_images.Picture = null,
    /// A picture the caller owns and outlives the sheet (the demo's pixels).
    borrowed: ?ds.Source = null,
    /// Why nothing can be shown, in words (`unreadable`).
    problem: []const u8 = "",
    /// Take the keyboard on the first frame.
    focus_on_open: bool = true,
    /// The links' and pictures' answers, at a stable address however the
    /// sheet is copied (the Markdown widget borrows pointers into it).
    state: *State,

    /// **Open a project file**: Markdown, a PNG picture, or text. `path` may
    /// be absolute (inside the project) or project-relative. A file that
    /// cannot be shown is a sheet that says why (`unreadable`); a path
    /// outside the project is `error.PathEscapesProject` and nothing is read.
    pub fn openFile(allocator: std.mem.Allocator, project: *const Project, path: []const u8) !Sheet {
        var rel_buffer: [chat_links.max_path_bytes]u8 = undefined;
        const rel = chat_links.projectRelative(&rel_buffer, project.root, path) orelse return error.PathEscapesProject;
        // The project's own rule, once more: what reads the file is the
        // same function that refuses it.
        const absolute = try project.resolve(allocator, rel);
        allocator.free(absolute);

        var sheet = try init(allocator, project, rel, rel);
        errdefer sheet.deinit();
        const arena = sheet.arena.allocator();
        const extension = std.fs.path.extension(rel);
        if (isPicture(extension)) {
            if (!picture_codec.isPicturePath(rel)) {
                sheet.setProblem("Only PNG and JPEG pictures show here; open it in your image viewer.");
                return sheet;
            }
            const bytes = project.readFile(allocator, rel, chat_images.max_png_bytes) catch |err| {
                sheet.setProblem(readProblem(arena, rel, err, chat_images.max_png_bytes));
                return sheet;
            };
            defer allocator.free(bytes);
            sheet.picture = chat_images.decode(allocator, bytes) catch {
                sheet.setProblem("This picture could not be read (damaged, an interlaced PNG or a CMYK JPEG).");
                return sheet;
            };
            sheet.kind = .picture;
            return sheet;
        }
        const bytes = project.readFile(arena, rel, max_file_bytes) catch |err| {
            sheet.setProblem(readProblem(arena, rel, err, max_file_bytes));
            return sheet;
        };
        if (std.mem.findScalar(u8, bytes[0..@min(bytes.len, 8192)], 0) != null) {
            sheet.setProblem("A binary file — there is no text to show.");
            return sheet;
        }
        if (isMarkdown(extension)) {
            sheet.kind = .markdown;
            sheet.text = bytes;
            return sheet;
        }
        sheet.kind = .text;
        try sheet.splitLines(bytes);
        return sheet;
    }

    /// What `openPicture` shows.
    pub const PictureSpec = struct {
        /// The header's words.
        caption: []const u8,
        /// The picture's file as the agent saw it (PNG), decoded whole.
        png: []const u8 = "",
        /// Shown when there are no bytes (or they cannot be read): a picture
        /// the caller owns for as long as the sheet is open.
        source: ?ds.Source = null,
    };

    /// **Open a picture the agent saw**, at its full size.
    pub fn openPicture(allocator: std.mem.Allocator, project: *const Project, spec: PictureSpec) !Sheet {
        var sheet = try init(allocator, project, spec.caption, "");
        errdefer sheet.deinit();
        sheet.kind = .picture;
        if (spec.png.len > 0) {
            if (chat_images.decode(allocator, spec.png)) |picture| {
                sheet.picture = picture;
                return sheet;
            } else |_| {}
        }
        if (spec.source) |source| {
            if (source.kind == .image) {
                sheet.borrowed = source;
                return sheet;
            }
        }
        sheet.setProblem("This picture could not be read.");
        return sheet;
    }

    fn init(allocator: std.mem.Allocator, project: *const Project, title: []const u8, rel: []const u8) !Sheet {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        // Both before `arena_state` is copied into the sheet: an allocation
        // after the copy would land in the stack's arena and leak.
        const path = try arena.dupe(u8, rel);
        const owned_title = try arena.dupe(u8, title);
        const state = try allocator.create(State);
        state.* = .{
            .allocator = allocator,
            .gallery = .{ .allocator = allocator, .project = project },
            .links = undefined,
            .resolver = undefined,
        };
        state.links = .{ .project = project, .cache = &state.paths, .folder = chat_links.folderOf(path) };
        state.resolver = .{ .gallery = &state.gallery, .folder = chat_links.folderOf(path) };
        return .{
            .allocator = allocator,
            .arena = arena_state,
            .title = owned_title,
            .path = path,
            .kind = .unreadable,
            .state = state,
        };
    }

    /// Record dvui's pointer-keyed texture hashes for every pixel buffer this
    /// sheet owns, before `deinit` frees them (so reused heap addresses cannot
    /// show an old picture).
    pub fn collectTextureKeys(self: *const Sheet, out: *std.ArrayList(u64), allocator: std.mem.Allocator) void {
        if (self.picture) |picture| {
            const source: dvui.ImageSource = .{ .pixels = .{ .rgba = picture.rgba, .width = picture.width, .height = picture.height } };
            out.append(allocator, source.hash()) catch {};
        }
        for (self.state.gallery.pictures[0..self.state.gallery.count]) |picture| {
            if (Gallery.sourceOf(picture)) |source| out.append(allocator, source.hash()) catch {};
        }
    }

    /// Free the file, the pictures and the answers.
    pub fn deinit(self: *Sheet) void {
        if (self.picture) |*picture| picture.deinit(self.allocator);
        self.state.gallery.deinit();
        self.allocator.destroy(self.state);
        self.arena.deinit();
        self.* = undefined;
    }

    fn setProblem(self: *Sheet, problem: []const u8) void {
        self.kind = .unreadable;
        self.problem = problem;
    }

    fn splitLines(self: *Sheet, bytes: []const u8) !void {
        const arena = self.arena.allocator();
        var list: std.ArrayList([]const u8) = .empty;
        var count: usize = 0;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw| {
            // A file ending in a newline has no line after it.
            if (lines.index == null and raw.len == 0) break;
            count += 1;
            if (list.items.len < max_listed_lines) try list.append(arena, try expandTabs(arena, std.mem.trimEnd(u8, raw, "\r")));
        }
        self.lines = list.items;
        self.line_count = count;
    }

    /// The picture to draw, if the sheet has one.
    pub fn pictureSource(self: *const Sheet) ?dvui.ImageSource {
        if (self.picture) |picture| return .{ .pixels = .{ .rgba = picture.rgba, .width = picture.width, .height = picture.height } };
        if (self.borrowed) |source| switch (source.kind) {
            .image => |image| return image,
            else => {},
        };
        return null;
    }
};

/// Answers the sheet's Markdown asks for while it draws, behind one pointer.
const State = struct {
    allocator: std.mem.Allocator,
    paths: chat_links.Cache = .{},
    links: chat_links.Links,
    gallery: Gallery,
    resolver: Resolver,
    /// What the Markdown body reports clicked this frame.
    clicked: []const u8 = "",
};

/// The pictures a Markdown document names, decoded once each.
const Gallery = struct {
    allocator: std.mem.Allocator,
    project: *const Project,
    count: usize = 0,
    keys: [max_pictures][]const u8 = undefined,
    pictures: [max_pictures]?chat_images.Picture = undefined,

    fn deinit(self: *Gallery) void {
        for (self.keys[0..self.count], self.pictures[0..self.count]) |key, *picture| {
            self.allocator.free(key);
            if (picture.*) |*found| found.deinit(self.allocator);
        }
        self.count = 0;
    }

    /// The picture `target` names — from `folder`, then from the root —
    /// decoded on first ask; null when it is not a PNG of the project.
    fn find(self: *Gallery, folder: []const u8, target: []const u8) ?dvui.ImageSource {
        for (self.keys[0..self.count], self.pictures[0..self.count]) |key, picture| {
            if (std.mem.eql(u8, key, target)) return sourceOf(picture);
        }
        if (self.count == max_pictures) return null;
        const key = self.allocator.dupe(u8, target) catch return null;
        const picture = self.load(folder, target);
        self.keys[self.count] = key;
        self.pictures[self.count] = picture;
        self.count += 1;
        return sourceOf(picture);
    }

    fn load(self: *Gallery, folder: []const u8, target: []const u8) ?chat_images.Picture {
        if (!picture_codec.isPicturePath(target)) return null;
        var cache: chat_links.Cache = .{};
        const links: chat_links.Links = .{ .project = self.project, .cache = &cache, .folder = folder };
        var buffer: [chat_links.max_path_bytes]u8 = undefined;
        const rel = links.target(&buffer, target) orelse return null;
        const bytes = self.project.readFile(self.allocator, rel, chat_images.max_png_bytes) catch return null;
        defer self.allocator.free(bytes);
        return chat_images.decode(self.allocator, bytes) catch null;
    }

    fn sourceOf(picture: ?chat_images.Picture) ?dvui.ImageSource {
        const found = picture orelse return null;
        return .{ .pixels = .{ .rgba = found.rgba, .width = found.width, .height = found.height } };
    }
};

/// The Markdown widget's picture resolver (`ds.chat.ImageResolver`).
const Resolver = struct {
    gallery: *Gallery,
    folder: []const u8,

    fn resolve(context: *const anyopaque, target: []const u8) ?dvui.ImageSource {
        const self: *const Resolver = @ptrCast(@alignCast(context));
        return self.gallery.find(self.folder, target);
    }
};

fn isMarkdown(extension: []const u8) bool {
    return std.ascii.eqlIgnoreCase(extension, ".md") or std.ascii.eqlIgnoreCase(extension, ".markdown");
}

fn isPicture(extension: []const u8) bool {
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".tga", ".hdr" }) |known| {
        if (std.ascii.eqlIgnoreCase(extension, known)) return true;
    }
    return false;
}

fn readProblem(arena: std.mem.Allocator, rel: []const u8, err: anyerror, limit: usize) []const u8 {
    return switch (err) {
        error.FileNotFound => std.fmt.allocPrint(arena, "{s} is not there — it may have been moved or deleted.", .{rel}),
        error.StreamTooLong => std.fmt.allocPrint(arena, "{s} is larger than {d} KiB — open it in your editor.", .{ rel, limit / 1024 }),
        error.IsDir => std.fmt.allocPrint(arena, "{s} is a folder.", .{rel}),
        else => std.fmt.allocPrint(arena, "{s} could not be read ({s}).", .{ rel, @errorName(err) }),
    } catch "The file could not be read.";
}

fn expandTabs(arena: std.mem.Allocator, line: []const u8) ![]const u8 {
    const tabs = std.mem.count(u8, line, "\t");
    if (tabs == 0) return line;
    const out = try arena.alloc(u8, line.len + tabs * (tab_width - 1));
    var at: usize = 0;
    for (line) |char| {
        if (char == '\t') {
            @memset(out[at..][0..tab_width], ' ');
            at += tab_width;
        } else {
            out[at] = char;
            at += 1;
        }
    }
    return out;
}

/// Draw the sheet over the chat `column` (physical). Answers the click.
pub fn draw(sheet: *Sheet, column: dvui.Rect.Physical, scene: ds.GlassSceneHandle) Action {
    const theme = ds.tokens.current;
    var action: Action = .none;
    const natural = dvui.windowRectScale().rectFromPhysical(column);
    const margin = theme.space_sm;
    const rect: dvui.Rect = .{
        .x = natural.x + margin,
        .y = natural.y + margin,
        .w = @min(@max(natural.w - margin * 2, 0), sheet_max_width),
        .h = @max(natural.h - margin * 2, 0),
    };
    var panel = ds.glass(@src())
        .rect(rect)
        .scene(scene)
        .gap(layout.snap(theme.space_sm))
        .padding(layout.snap(theme.space_md))
        .radius(theme.radius_lg)
        .draw();
    defer panel.deinit();
    if (panel.floater) |floating| {
        const id = floating.data().id;
        sheet.subwindow = id;
        if (dvui.firstFrame(id) and sheet.focus_on_open) dvui.focusSubwindow(id, null);
        const bounds = floating.data().rectScale().r;
        for (dvui.events()) |*event| {
            if (event.evt != .mouse) continue;
            if (event.evt.mouse.action == .press and bounds.contains(event.evt.mouse.p)) dvui.focusSubwindow(id, event.num);
        }
    }

    {
        var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
        defer header.deinit();
        const icon = if (sheet.kind == .picture)
            ds.Source.namedIcon("image", ds.icons.image)
        else
            ds.Source.namedIcon("file-text", ds.icons.file_text);
        ds.icon(@src(), icon).style(.muted).size(.md).gravityY(0.5).draw();
        dvui.labelNoFmt(@src(), sheet.title, .{ .ellipsize = true }, .{
            .font = ds.fontMonoMedium(theme.font_size_md),
            .color_text = .{ .color = theme.text_primary },
            .gravity_y = 0.5,
            .expand = .horizontal,
        });
        if (sheet.place) |place| if (place.count > 1) {
            var buffer: [48]u8 = undefined;
            dvui.labelNoFmt(@src(), std.fmt.bufPrint(&buffer, "{d} of {d}", .{ place.number, place.count }) catch "", .{}, .{
                .font = ds.font(theme.font_size_sm),
                .color_text = .{ .color = theme.text_muted },
                .gravity_y = 0.5,
                .tag = place_tag,
            });
            if (ds.iconButton(@src(), "previous_picture", ds.icons.chevron_left).variant(.ghost).size(.sm).disabled(place.number == 1).tag(previous_tag).draw()) action = .previous;
            if (ds.iconButton(@src(), "next_picture", ds.icons.chevron_right).variant(.ghost).size(.sm).disabled(place.number == place.count).tag(next_tag).draw()) action = .next;
        };
        if (ds.iconButton(@src(), "close_document", ds.icons.x).variant(.ghost).size(.sm).tag(close_tag).draw()) action = .close;
    }

    {
        // dvui's scroll container reports its whole content height as its
        // minimum; this box caps what the page can claim (the script view's
        // trick), so the sheet keeps the column's height.
        var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .max_size_content = .{ .w = dvui.max_float_safe, .h = 25 },
            .tag = viewport_tag,
            .background = true,
            .color_fill = .{ .color = theme.surface_0 },
            .corners = dvui.CornerRect.round(theme.radius_sm),
        });
        defer viewport.deinit();
        if (sheet.kind == .picture) {
            drawPicture(sheet, viewport.data().contentRect().size());
        } else {
            var scroll = ds.scrollArea(@src()).expand(.both).draw();
            defer scroll.deinit();
            var page = dvui.box(@src(), .{ .dir = .vertical }, .{
                .expand = .horizontal,
                .padding = ds.paddingXY(layout.snap(theme.space_md), layout.snap(theme.space_sm)),
            });
            defer page.deinit();
            switch (sheet.kind) {
                .markdown => {
                    const state = sheet.state;
                    state.clicked = "";
                    ds.chat.markdown(@src(), sheet.text)
                        .paths(state.links.filter())
                        .images(.{ .context = &state.resolver, .resolve = Resolver.resolve })
                        .clicked(&state.clicked)
                        .draw();
                    if (state.clicked.len > 0) action = .{ .open = state.clicked };
                },
                .text => drawListing(sheet),
                .unreadable, .picture => drawWrapped(@src(), sheet.problem, ds.font(theme.font_size_sm), theme.text_muted),
            }
        }
    }
    return action;
}

/// The picture, fitted inside `room` (logical) and never past its own size:
/// one image pixel to one physical pixel at most (`ds.imageNaturalSize`).
fn drawPicture(sheet: *Sheet, room: dvui.Size) void {
    const theme = ds.tokens.current;
    const source = sheet.pictureSource() orelse {
        drawWrapped(@src(), sheet.problem, ds.font(theme.font_size_sm), theme.text_muted);
        return;
    };
    const natural = ds.imageNaturalSize(source) catch room;
    const fitted = ds.imageFitInside(natural, room);
    _ = dvui.image(@src(), .{ .source = source, .shrink = .ratio }, .{
        .min_size_content = .{ .w = layout.snapDown(fitted.w), .h = layout.snapDown(fitted.h) },
        .gravity_x = 0.5,
        .gravity_y = 0.5,
        .tag = picture_tag,
        .corners = dvui.CornerRect.round(theme.radius_sm),
    });
}

/// The numbered lines of a text file, wrapped to the sheet.
fn drawListing(sheet: *Sheet) void {
    const theme = ds.tokens.current;
    const mono = ds.fontMono(theme.font_size_sm);
    // The gutter is as wide as the widest number it shows, on the grid.
    var widest_buffer: [12]u8 = undefined;
    const widest = std.fmt.bufPrint(&widest_buffer, "{d}", .{@max(sheet.lines.len, 1)}) catch "9999";
    const gutter = layout.snapUp(mono.textSize(widest).w);
    for (sheet.lines, 1..) |text, number| {
        // As tall as its text, rounded up to a physical pixel, so five
        // hundred lines do not add up to a fraction.
        const row_src = @src();
        var row = dvui.box(row_src, .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
            .id_extra = number,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.snappedHeight(row_src, number, 0) },
        });
        {
            // The gutter: first in the row, as tall as it (a wrapped line's
            // number stays level with its first line, and the layout lint
            // sees nothing off the row's centre), the number right-aligned
            // inside it. A gravity on the label itself would send it to the
            // row's far end.
            var gutter_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .id_extra = number,
                .expand = .vertical,
                .min_size_content = .{ .w = gutter, .h = 0 },
            });
            defer gutter_box.deinit();
            var number_buffer: [12]u8 = undefined;
            dvui.labelNoFmt(@src(), std.fmt.bufPrint(&number_buffer, "{d}", .{number}) catch "", .{}, .{
                .id_extra = number,
                .font = mono,
                .color_text = .{ .color = theme.text_ghost },
                .gravity_x = 1,
                .padding = dvui.Rect.all(0),
            });
        }
        var code = dvui.textLayout(@src(), .{ .break_lines = true }, .{
            .id_extra = number,
            .expand = .horizontal,
            .background = false,
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
            .font = mono,
            .color_text = .{ .color = theme.text_secondary },
        });
        // An empty line still has a line's height.
        code.addText(if (text.len == 0) " " else text, .{});
        code.deinit();
        row.deinit();
    }
    if (sheet.line_count > sheet.lines.len) {
        var buffer: [160]u8 = undefined;
        const note = std.fmt.bufPrint(&buffer, "Lines 1–{d} of {d}; open the file in your editor for the rest.", .{ sheet.lines.len, sheet.line_count }) catch "";
        drawWrapped(@src(), note, ds.font(theme.font_size_sm), theme.text_muted);
    }
}

fn drawWrapped(src: std.builtin.SourceLocation, text: []const u8, text_font: dvui.Font, color: dvui.Color) void {
    var wrapped = dvui.textLayout(src, .{ .break_lines = true }, .{
        .expand = .horizontal,
        .background = false,
        .padding = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .font = text_font,
        .color_text = .{ .color = color },
    });
    defer wrapped.deinit();
    wrapped.addText(text, .{});
}

test {
    _ = @import("document_sheet_tests.zig");
}
