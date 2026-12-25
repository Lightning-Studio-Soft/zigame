//! **The docs site**:
//! the same Markdown the agent reads — `README.md`, `AGENTS.md`,
//! `CHANGELOG.md`, every `docs/*.md` — plus the component reference, rendered
//! into static HTML pages with a sidebar, and a link checker over the result.
//!
//! Pure: sources in, pages out. `main.zig` writes them and reads them back to
//! check; `site_tests.zig` renders the real repository in memory.
//!
//! **Links.** A relative link is resolved against the file it is written in:
//! to a rendered page it becomes that page (`PACKAGING.md#updates` →
//! `packaging.html#updates`); to any other file in the repository it becomes
//! that file on GitHub at `ref` (`../src/x.zig` → `…/blob/<ref>/src/x.zig`; a
//! picture `…/raw/<ref>/…`, its bytes, so the README's pictures show here too),
//! checked to exist; one that climbs out of the repository or names nothing
//! is **broken**. Plain-text mentions (`docs/UI.md`, `docs/UI.md → "Theme"`)
//! link to the page and heading they name when both exist. `check` then walks
//! every `href` of the OUTPUT and fails on a page or an anchor that is not
//! there — GitHub's heading ids, so an anchor that works in the repository
//! works here.
const std = @import("std");
const markdown = @import("markdown.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// Where repository links point.
pub const repo_url = "https://github.com/Lightning-Studio-Soft/zigame";

/// A Markdown file of the repository, by its repository-relative path.
pub const Source = struct {
    /// `docs/EDITOR.md`, `AGENTS.md` — forward slashes.
    path: []const u8,
    bytes: []const u8,
};

/// Answers "is this a file (or a directory) in the repository?".
pub const Repository = struct {
    context: *anyopaque,
    kind: *const fn (context: *anyopaque, path: []const u8) ?EntryKind,

    pub const EntryKind = enum { file, directory };
};

/// What to build the site from.
pub const Options = struct {
    sources: []const Source,
    repository: Repository,
    /// The git ref repository links point at (`master`, `v0.1.0`).
    ref: []const u8 = "master",
    /// The engine version shown in the header ("" hides it).
    engine: []const u8 = "",
};

/// One output file.
pub const Output = struct {
    /// File name in the output directory (`packaging.html`, `style.css`).
    name: []const u8,
    bytes: []const u8,
};

/// A link that goes nowhere.
pub const Broken = struct {
    /// The page it is on (an output name) or the source it was written in.
    page: []const u8,
    href: []const u8,
    reason: []const u8,
};

/// What `build` made.
pub const Site = struct {
    outputs: []const Output,
    /// The pages, in sidebar order.
    pages: []const Page,
    /// Links found broken while rendering (a repository file that is not there,
    /// a path that climbs out of the repository).
    broken: []const Broken,
    /// Links to other files in the repository (checked to exist).
    repository_links: usize,
};

/// A rendered page.
pub const Page = struct {
    /// Where it came from: a repository path, or "" for a generated page.
    source: []const u8,
    /// Output file name.
    name: []const u8,
    /// The page's `#` heading.
    title: []const u8,
    /// The sidebar's shorter name (`zigame — Packaging` → `Packaging`).
    nav_title: []const u8,
    group: Group,
    markdown: []const u8,
    headings: []const markdown.Heading = &.{},
};

/// Sidebar sections, in order.
pub const Group = enum {
    start,
    making_games,
    editor,
    shipping,
    engine,
    other,

    pub fn title(self: Group) []const u8 {
        return switch (self) {
            .start => "Start here",
            .making_games => "Making games",
            .editor => "The editor and the agent",
            .shipping => "Shipping",
            .engine => "Inside the engine",
            .other => "More",
        };
    }
};

/// Where each known file sits in the sidebar, in order. A file that is not
/// listed still gets a page, under "More", so a new doc is never left out.
const placement = [_]struct { path: []const u8, group: Group }{
    .{ .path = "README.md", .group = .start },
    .{ .path = "docs/FEATURES.md", .group = .start },
    .{ .path = "AGENTS.md", .group = .start },
    .{ .path = "CHANGELOG.md", .group = .start },
    .{ .path = "docs/GAME_QUALITY.md", .group = .making_games },
    .{ .path = "docs/PROJECT_FORMAT.md", .group = .making_games },
    .{ .path = components_path, .group = .making_games },
    .{ .path = "docs/SCRIPTING.md", .group = .making_games },
    .{ .path = "docs/STORY.md", .group = .making_games },
    .{ .path = "docs/COMMANDS.md", .group = .making_games },
    .{ .path = "docs/TESTING.md", .group = .making_games },
    .{ .path = "docs/TEMPLATES.md", .group = .making_games },
    .{ .path = "docs/NETWORKING.md", .group = .making_games },
    .{ .path = "docs/UI.md", .group = .making_games },
    .{ .path = "docs/HUD.md", .group = .making_games },
    .{ .path = "docs/CONTROLS.md", .group = .making_games },
    .{ .path = "docs/ASSETS.md", .group = .making_games },
    .{ .path = "docs/PHYSICS.md", .group = .making_games },
    .{ .path = "docs/NAVIGATION.md", .group = .making_games },
    .{ .path = "docs/CLOTH.md", .group = .making_games },
    .{ .path = "docs/AUDIO.md", .group = .making_games },
    .{ .path = "docs/RENDERING.md", .group = .making_games },
    .{ .path = "docs/EFFECTS.md", .group = .making_games },
    .{ .path = "docs/FIGHTING.md", .group = .making_games },
    .{ .path = "docs/EDITOR.md", .group = .editor },
    .{ .path = "docs/HISTORY.md", .group = .editor },
    .{ .path = "docs/PACKAGING.md", .group = .shipping },
    .{ .path = "docs/WEB.md", .group = .shipping },
    .{ .path = "docs/PRIVACY.md", .group = .shipping },
    .{ .path = "CONTRIBUTING.md", .group = .engine },
    .{ .path = "docs/ARCHITECTURE.md", .group = .engine },
};

/// The generated component reference's pseudo-path (never a file).
pub const components_path = "<components>";

/// The block `zigame docs components` writes into docs/PROJECT_FORMAT.md
/// (`src/components/docs.zig`), which `components/docs_tests.zig` holds equal
/// to the registry — so the reference page is the registry's own words.
pub const components_begin = "<!-- generated: components (zigame docs components) -->";
pub const components_end = "<!-- /generated -->";

/// The output file a repository path renders to: `README.md` → `index.html`,
/// `docs/PROJECT_FORMAT.md` → `project-format.html`. Null for anything that
/// is not a Markdown page of the site.
pub fn pageName(arena: Allocator, path: []const u8) !?[]const u8 {
    if (std.mem.eql(u8, path, "README.md")) return "index.html";
    if (std.mem.eql(u8, path, components_path)) return "components.html";
    if (!std.mem.endsWith(u8, path, ".md")) return null;
    const stem = std.fs.path.basenamePosix(path);
    const bare = stem[0 .. stem.len - 3];
    var out: std.ArrayList(u8) = .empty;
    for (bare) |byte| try out.append(arena, if (byte == '_') '-' else std.ascii.toLower(byte));
    try out.appendSlice(arena, ".html");
    return out.items;
}

/// Build every page and the stylesheet.
pub fn build(arena: Allocator, options: Options) !Site {
    var pages: std.ArrayList(Page) = .empty;
    var project_format: ?[]const u8 = null;
    for (options.sources) |source| {
        const name = (try pageName(arena, source.path)) orelse continue;
        if (std.mem.eql(u8, source.path, "docs/PROJECT_FORMAT.md")) project_format = source.bytes;
        try pages.append(arena, .{
            .source = source.path,
            .name = name,
            .title = "",
            .nav_title = "",
            .group = groupOf(source.path),
            .markdown = source.bytes,
        });
    }
    if (project_format) |bytes| {
        if (componentsPage(arena, bytes)) |text| {
            try pages.append(arena, .{
                .source = components_path,
                .name = "components.html",
                .title = "",
                .nav_title = "",
                .group = .making_games,
                .markdown = try text,
            });
        }
    }
    std.mem.sort(Page, pages.items, {}, pageOrder);

    // First pass: every page's headings, so a mention can link to a section.
    for (pages.items) |*page| {
        const first = try markdown.render(arena, page.markdown, null);
        page.headings = first.headings;
        page.title = if (first.title.len > 0) first.title else page.source;
        page.nav_title = try navTitle(arena, page.source, page.title);
    }

    var linker: LinkContext = .{ .arena = arena, .options = options, .pages = pages.items };
    var outputs: std.ArrayList(Output) = .empty;
    for (pages.items) |*page| {
        linker.current = page;
        const rendered = try markdown.render(arena, page.markdown, linker.interface());
        page.headings = rendered.headings;
        try outputs.append(arena, .{ .name = page.name, .bytes = try layout(arena, options, pages.items, page, rendered.html) });
    }
    try outputs.append(arena, .{ .name = "style.css", .bytes = stylesheet });
    return .{
        .outputs = outputs.items,
        .pages = pages.items,
        .broken = linker.broken.items,
        .repository_links = linker.repository_links,
    };
}

fn groupOf(path: []const u8) Group {
    for (placement) |entry| {
        if (std.mem.eql(u8, entry.path, path)) return entry.group;
    }
    return .other;
}

fn rankOf(path: []const u8) usize {
    for (placement, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.path, path)) return index;
    }
    return placement.len;
}

fn pageOrder(_: void, left: Page, right: Page) bool {
    if (left.group != right.group) return @backingInt(left.group) < @backingInt(right.group);
    const left_rank = rankOf(left.source);
    const right_rank = rankOf(right.source);
    if (left_rank != right_rank) return left_rank < right_rank;
    return std.mem.order(u8, left.source, right.source) == .lt;
}

/// Sidebar names for the pages whose `#` heading is only `zigame`.
const nav_overrides = [_]struct { path: []const u8, title: []const u8 }{
    .{ .path = "README.md", .title = "Home" },
    .{ .path = "AGENTS.md", .title = "The repository guide (AGENTS.md)" },
};

/// `zigame — Packaging` → `Packaging`, `zigame — project templates` →
/// `Project templates`; README and AGENTS.md have names of their own.
fn navTitle(arena: Allocator, path: []const u8, title: []const u8) ![]const u8 {
    for (nav_overrides) |entry| {
        if (std.mem.eql(u8, entry.path, path)) return entry.title;
    }
    var short = title;
    for ([_][]const u8{ "zigame \u{2014} ", "zigame - " }) |prefix| {
        if (std.mem.startsWith(u8, title, prefix) and title.len > prefix.len) short = title[prefix.len..];
    }
    if (short.len == 0 or !std.ascii.isLower(short[0])) return short;
    const copy = try arena.dupe(u8, short);
    copy[0] = std.ascii.toUpper(copy[0]);
    return copy;
}

/// The component reference page, from PROJECT_FORMAT.md's generated block.
fn componentsPage(arena: Allocator, project_format: []const u8) ?Allocator.Error![]const u8 {
    const begin = std.mem.indexOf(u8, project_format, components_begin) orelse return null;
    const after = begin + components_begin.len;
    const end = std.mem.indexOfPos(u8, project_format, after, components_end) orelse return null;
    const table = std.mem.trim(u8, project_format[after..end], "\r\n");
    return std.fmt.allocPrint(arena,
        \\# Component reference
        \\
        \\Every built-in component, its fields, their types, defaults and ranges — written
        \\once, in each component's own source file, and generated from the component
        \\registry by `zigame docs components` (the same words the drawer's tooltips, the
        \\JSON Schema the agent reads and `docs/PROJECT_FORMAT.md` carry). A scene file
        \\lists components in this order.
        \\
        \\{s}
        \\
    , .{table});
}

// ─── Links ───────────────────────────────────────────────────────────────────

const LinkContext = struct {
    arena: Allocator,
    options: Options,
    pages: []const Page,
    current: *const Page = undefined,
    broken: std.ArrayList(Broken) = .empty,
    repository_links: usize = 0,

    fn interface(self: *LinkContext) markdown.Linker {
        return .{ .context = self, .destination = destination, .page = page, .heading = heading, .image = image };
    }

    fn destination(context: *anyopaque, raw: []const u8) []const u8 {
        const self: *LinkContext = @ptrCast(@alignCast(context));
        return self.resolve(raw, .link) catch raw;
    }

    /// A picture's file is GitHub's `raw` address (the bytes); a link's is
    /// `blob`, the page that shows it.
    fn image(context: *anyopaque, raw: []const u8) []const u8 {
        const self: *LinkContext = @ptrCast(@alignCast(context));
        return self.resolve(raw, .image) catch raw;
    }

    fn resolve(self: *LinkContext, raw: []const u8, use: enum { link, image }) ![]const u8 {
        if (raw.len == 0 or raw[0] == '#') return raw;
        if (hasScheme(raw)) return raw;
        const hash = std.mem.indexOfScalar(u8, raw, '#');
        const path_part = if (hash) |at| raw[0..at] else raw;
        const fragment = if (hash) |at| raw[at..] else "";
        const base = if (std.mem.eql(u8, self.current.source, components_path)) "docs" else std.fs.path.dirnamePosix(self.current.source) orelse "";
        const resolved = normalise(self.arena, base, path_part) catch {
            try self.note(raw, "climbs out of the repository");
            return raw;
        };
        for (self.pages) |candidate| {
            if (std.mem.eql(u8, candidate.source, resolved)) return std.fmt.allocPrint(self.arena, "{s}{s}", .{ candidate.name, fragment });
        }
        const kind = self.options.repository.kind(self.options.repository.context, resolved) orelse {
            try self.note(raw, "names nothing in the repository");
            return raw;
        };
        self.repository_links += 1;
        const verb = if (kind == .directory) "tree" else if (use == .image) "raw" else "blob";
        return std.fmt.allocPrint(self.arena, "{s}/{s}/{s}/{s}{s}", .{ repo_url, verb, self.options.ref, resolved, fragment });
    }

    fn note(self: *LinkContext, href: []const u8, reason: []const u8) !void {
        try self.broken.append(self.arena, .{ .page = self.current.source, .href = href, .reason = reason });
    }

    fn page(context: *anyopaque, path: []const u8) ?[]const u8 {
        const self: *LinkContext = @ptrCast(@alignCast(context));
        for (self.pages) |candidate| {
            if (std.mem.eql(u8, candidate.source, path)) return candidate.name;
        }
        return null;
    }

    fn heading(context: *anyopaque, href: []const u8, text: []const u8) ?[]const u8 {
        const self: *LinkContext = @ptrCast(@alignCast(context));
        for (self.pages) |candidate| {
            if (!std.mem.eql(u8, candidate.name, href)) continue;
            for (candidate.headings) |entry| {
                if (std.mem.eql(u8, entry.text, text)) return entry.id;
            }
            // Loosely: case and a trailing parenthesis aside ("Saves" names
            // "Saves (the format)").
            for (candidate.headings) |entry| {
                if (entry.text.len >= text.len and std.ascii.eqlIgnoreCase(entry.text[0..text.len], text) and
                    (entry.text.len == text.len or entry.text[text.len] == ' ')) return entry.id;
            }
        }
        return null;
    }
};

fn hasScheme(text: []const u8) bool {
    for ([_][]const u8{ "http://", "https://", "mailto:" }) |scheme| {
        if (std.mem.startsWith(u8, text, scheme)) return true;
    }
    return false;
}

/// `base` + `relative`, with `.` and `..` folded; an error when it climbs
/// above the repository root. An empty relative path is `base` itself.
pub fn normalise(arena: Allocator, base: []const u8, relative: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    const absolute = relative.len > 0 and relative[0] == '/';
    if (!absolute) {
        var base_parts = std.mem.tokenizeScalar(u8, base, '/');
        while (base_parts.next()) |part| try parts.append(arena, part);
    }
    var relative_parts = std.mem.tokenizeScalar(u8, relative, '/');
    while (relative_parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len == 0) return error.OutsideRepository;
            _ = parts.pop();
            continue;
        }
        try parts.append(arena, part);
    }
    return std.mem.join(arena, "/", parts.items);
}

// ─── Layout ──────────────────────────────────────────────────────────────────

fn layout(arena: Allocator, options: Options, pages: []const Page, page: *const Page, body: []const u8) ![]const u8 {
    var out: Writer.Allocating = .init(arena);
    const writer = &out.writer;
    try writer.writeAll("<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>");
    try markdown.writeEscaped(writer, page.title);
    try writer.writeAll(" \u{00b7} zigame docs</title>\n<link rel=\"stylesheet\" href=\"style.css\">\n</head>\n<body>\n<header class=\"top\"><a class=\"brand\" href=\"index.html\">zigame</a>");
    if (options.engine.len > 0) {
        try writer.writeAll("<span class=\"engine\">engine ");
        try markdown.writeEscaped(writer, options.engine);
        try writer.writeAll("</span>");
    }
    try writer.writeAll("</header>\n<div class=\"layout\">\n<nav class=\"sidebar\" aria-label=\"Pages\">\n");
    var group: ?Group = null;
    for (pages) |entry| {
        if (group != entry.group) {
            if (group != null) try writer.writeAll("</ul>\n");
            try writer.writeAll("<p class=\"group\">");
            try writer.writeAll(entry.group.title());
            try writer.writeAll("</p>\n<ul>\n");
            group = entry.group;
        }
        try writer.writeAll("<li><a href=\"");
        try markdown.writeEscaped(writer, entry.name);
        try writer.writeAll("\"");
        if (entry.name.ptr == page.name.ptr) try writer.writeAll(" aria-current=\"page\"");
        try writer.writeAll(">");
        try markdown.writeEscaped(writer, entry.nav_title);
        try writer.writeAll("</a></li>\n");
    }
    if (group != null) try writer.writeAll("</ul>\n");
    try writer.writeAll("</nav>\n<main class=\"content\">\n");
    try writer.writeAll(body);
    try writer.writeAll("</main>\n");

    var sections: usize = 0;
    for (page.headings) |entry| {
        if (entry.level == 2) sections += 1;
    }
    if (sections >= 2) {
        try writer.writeAll("<aside class=\"toc\" aria-label=\"On this page\">\n<p class=\"group\">On this page</p>\n<ul>\n");
        for (page.headings) |entry| {
            if (entry.level != 2) continue;
            try writer.writeAll("<li><a href=\"#");
            try markdown.writeEscaped(writer, entry.id);
            try writer.writeAll("\">");
            try markdown.writeEscaped(writer, entry.text);
            try writer.writeAll("</a></li>\n");
        }
        try writer.writeAll("</ul>\n</aside>\n");
    }
    try writer.writeAll("</div>\n<footer>");
    if (page.source.len > 0 and !std.mem.eql(u8, page.source, components_path)) {
        try writer.print("Rendered from <a href=\"{s}/blob/", .{repo_url});
        try markdown.writeEscaped(writer, options.ref);
        try writer.writeAll("/");
        try markdown.writeEscaped(writer, page.source);
        try writer.writeAll("\">");
        try markdown.writeEscaped(writer, page.source);
        try writer.writeAll("</a>, the file the agent reads.");
    } else {
        try writer.writeAll("Generated from the component registry (<code>zigame docs components</code>).");
    }
    try writer.writeAll(" Built by <code>tools/zig build docs-site</code>.</footer>\n</body>\n</html>\n");
    return out.toOwnedSlice();
}

// ─── The link checker ────────────────────────────────────────────────────────

/// What `check` counted.
pub const Checked = struct {
    broken: []const Broken,
    /// Links to another page or an anchor of the site.
    internal: usize,
    /// `http(s)://` and `mailto:` links, not fetched.
    external: usize,
};

/// Walk every `href="…"` and `src="…"` in the HTML outputs: a link to another
/// output must name one that exists, and a `#fragment` an `id` on that page.
pub fn check(arena: Allocator, outputs: []const Output) !Checked {
    var ids: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(void)) = .empty;
    for (outputs) |output| {
        var set: std.StringHashMapUnmanaged(void) = .empty;
        var attributes = Attributes{ .html = output.bytes, .name = " id=\"" };
        while (attributes.next()) |value| try set.put(arena, try unescapeHtml(arena, value), {});
        try ids.put(arena, output.name, set);
    }
    var result: Checked = .{ .broken = &.{}, .internal = 0, .external = 0 };
    var broken: std.ArrayList(Broken) = .empty;
    for (outputs) |output| {
        if (!std.mem.endsWith(u8, output.name, ".html")) continue;
        for ([_][]const u8{ " href=\"", " src=\"" }) |attribute| {
            var links = Attributes{ .html = output.bytes, .name = attribute };
            while (links.next()) |escaped_value| {
                const href = try unescapeHtml(arena, escaped_value);
                if (hasScheme(href)) {
                    result.external += 1;
                    continue;
                }
                result.internal += 1;
                const hash = std.mem.indexOfScalar(u8, href, '#');
                const file = if (hash) |at| href[0..at] else href;
                const fragment = if (hash) |at| href[at + 1 ..] else "";
                const target = if (file.len == 0) output.name else file;
                const target_ids = ids.get(target) orelse {
                    try broken.append(arena, .{ .page = output.name, .href = href, .reason = "no such page in the site" });
                    continue;
                };
                if (fragment.len > 0 and !target_ids.contains(fragment)) {
                    try broken.append(arena, .{ .page = output.name, .href = href, .reason = "no such anchor on that page" });
                }
            }
        }
    }
    result.broken = broken.items;
    return result;
}

/// Every value of one attribute (`name` is ` href="`, with its leading space).
const Attributes = struct {
    html: []const u8,
    name: []const u8,
    index: usize = 0,

    fn next(self: *Attributes) ?[]const u8 {
        const at = std.mem.indexOfPos(u8, self.html, self.index, self.name) orelse return null;
        const start = at + self.name.len;
        const end = std.mem.indexOfScalarPos(u8, self.html, start, '"') orelse return null;
        self.index = end + 1;
        return self.html[start..end];
    }
};

fn unescapeHtml(arena: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '&') == null) return text;
    var out = text;
    for ([_][2][]const u8{ .{ "&quot;", "\"" }, .{ "&lt;", "<" }, .{ "&gt;", ">" }, .{ "&amp;", "&" } }) |pair| {
        out = try std.mem.replaceOwned(u8, arena, out, pair[0], pair[1]);
    }
    return out;
}

// ─── The stylesheet ──────────────────────────────────────────────────────────

/// One stylesheet for every page: a readable column, the sidebar, light and
/// dark from the reader's own setting, tables that scroll on a phone.
pub const stylesheet =
    \\:root {
    \\  --bg: #ffffff; --fg: #1f2328; --muted: #59636e; --line: #d1d9e0;
    \\  --panel: #f6f8fa; --accent: #0969da; --code: #eff2f5;
    \\  color-scheme: light dark;
    \\}
    \\@media (prefers-color-scheme: dark) {
    \\  :root { --bg: #0d1117; --fg: #e6edf3; --muted: #9198a1; --line: #30363d;
    \\          --panel: #151b23; --accent: #4493f8; --code: #1f2630; }
    \\}
    \\* { box-sizing: border-box; }
    \\html { -webkit-text-size-adjust: 100%; }
    \\body { margin: 0; background: var(--bg); color: var(--fg);
    \\  font: 16px/1.6 -apple-system, BlinkMacSystemFont, "Segoe UI", system-ui, sans-serif; }
    \\a { color: var(--accent); text-decoration: none; }
    \\a:hover { text-decoration: underline; }
    \\header.top { display: flex; align-items: baseline; gap: 12px; padding: 12px 24px;
    \\  border-bottom: 1px solid var(--line); background: var(--panel); position: sticky; top: 0; z-index: 1; }
    \\header.top .brand { font-weight: 600; font-size: 18px; color: var(--fg); }
    \\header.top .engine { color: var(--muted); font: 13px ui-monospace, SFMono-Regular, Consolas, monospace; }
    \\.layout { display: grid; grid-template-columns: 240px minmax(0, 1fr) 220px; gap: 32px;
    \\  max-width: 1400px; margin: 0 auto; padding: 0 24px; }
    \\nav.sidebar, aside.toc { position: sticky; top: 56px; align-self: start;
    \\  max-height: calc(100vh - 56px); overflow-y: auto; padding: 16px 0; font-size: 14px; }
    \\nav.sidebar ul, aside.toc ul { list-style: none; margin: 0 0 12px; padding: 0; }
    \\nav.sidebar li a, aside.toc li a { display: block; padding: 3px 8px; border-radius: 6px; color: var(--fg); }
    \\nav.sidebar li a[aria-current="page"] { background: var(--code); font-weight: 600; }
    \\aside.toc li a { color: var(--muted); }
    \\p.group { margin: 12px 8px 4px; font-size: 12px; font-weight: 600; text-transform: uppercase;
    \\  letter-spacing: 0.04em; color: var(--muted); }
    \\main.content { padding: 24px 0 64px; min-width: 0; max-width: 100%; overflow-wrap: anywhere; }
    \\main.content pre, main.content pre code { overflow-wrap: normal; }
    \\main.content h1 { font-size: 32px; line-height: 1.25; border-bottom: 1px solid var(--line); padding-bottom: 8px; }
    \\main.content h2 { font-size: 24px; border-bottom: 1px solid var(--line); padding-bottom: 6px; margin-top: 40px; }
    \\main.content h3 { font-size: 19px; margin-top: 28px; }
    \\main.content h1, main.content h2, main.content h3, main.content h4 { position: relative; scroll-margin-top: 64px; }
    \\a.anchor { position: absolute; left: -20px; padding-right: 4px; color: var(--muted); opacity: 0; }
    \\h1:hover a.anchor, h2:hover a.anchor, h3:hover a.anchor, h4:hover a.anchor { opacity: 1; }
    \\code { font: 0.875em ui-monospace, SFMono-Regular, Consolas, monospace; background: var(--code);
    \\  padding: 0.15em 0.35em; border-radius: 4px; }
    \\pre { background: var(--code); padding: 14px 16px; border-radius: 8px; overflow-x: auto; line-height: 1.45; }
    \\pre code { background: none; padding: 0; font-size: 13.5px; }
    \\blockquote { margin: 0; padding: 0 16px; color: var(--muted); border-left: 4px solid var(--line); }
    \\.table-wrap { overflow-x: auto; margin: 16px 0; }
    \\table { border-collapse: collapse; font-size: 14px; }
    \\th, td { border: 1px solid var(--line); padding: 6px 12px; vertical-align: top; }
    \\th { background: var(--panel); text-align: left; }
    \\hr { border: 0; border-top: 1px solid var(--line); margin: 32px 0; }
    \\li.task { list-style: none; margin-left: -1.3em; }
    \\.task-wip { display: inline-block; width: 1em; text-align: center; font-weight: 700; color: var(--accent); }
    \\img { max-width: 100%; }
    \\footer { max-width: 1400px; margin: 0 auto; padding: 16px 24px 32px; color: var(--muted); font-size: 13px;
    \\  border-top: 1px solid var(--line); }
    \\@media (max-width: 1100px) { .layout { grid-template-columns: 220px minmax(0, 1fr); } aside.toc { display: none; } }
    \\@media (max-width: 760px) {
    \\  .layout { display: flex; flex-direction: column; padding: 0 16px; }
    \\  main.content { order: 1; }
    \\  nav.sidebar { order: 2; position: static; max-height: none; border-top: 1px solid var(--line); }
    \\  header.top { padding: 12px 16px; }
    \\  a.anchor { display: none; }
    \\}
    \\
;
