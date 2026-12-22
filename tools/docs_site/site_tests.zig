//! The docs site (`site.zig`): link resolution and the checker on fixtures,
//! then **the real repository** — every Markdown file `build.zig` embeds,
//! rendered in memory and link-checked, so a broken intra-doc link or anchor
//! fails `tools/zig build test` in the commit that wrote it.
const std = @import("std");
const site = @import("site.zig");
const bundle = @import("docs_bundle");
const repo_paths = @import("repo_paths");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

/// A repository with a fixed set of paths.
const FakeRepository = struct {
    files: []const []const u8,
    directories: []const []const u8 = &.{},

    fn repository(self: *FakeRepository) site.Repository {
        return .{ .context = self, .kind = kind };
    }

    fn kind(context: *anyopaque, path: []const u8) ?site.Repository.EntryKind {
        const self: *FakeRepository = @ptrCast(@alignCast(context));
        for (self.files) |file| {
            if (std.mem.eql(u8, file, path)) return .file;
        }
        for (self.directories) |directory| {
            if (std.mem.eql(u8, directory, path)) return .directory;
        }
        return null;
    }
};

/// The repository on disk, rooted where `build.zig` says it is.
const DiskRepository = struct {
    root: []const u8,

    fn repository(self: *DiskRepository) site.Repository {
        return .{ .context = self, .kind = kind };
    }

    fn kind(context: *anyopaque, path: []const u8) ?site.Repository.EntryKind {
        const self: *DiskRepository = @ptrCast(@alignCast(context));
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ self.root, path }) catch return null;
        const stat = std.Io.Dir.cwd().statFile(testing.io, full, .{}) catch return null;
        return if (stat.kind == .directory) .directory else .file;
    }
};

test "a page is named after its file, README is the index" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try expectEqualStrings("index.html", (try site.pageName(allocator, "README.md")).?);
    try expectEqualStrings("project-format.html", (try site.pageName(allocator, "docs/PROJECT_FORMAT.md")).?);
    try expectEqualStrings("agents.html", (try site.pageName(allocator, "AGENTS.md")).?);
    try expect((try site.pageName(allocator, "src/x.zig")) == null);
    try expectEqualStrings("docs/UI.md", try site.normalise(allocator, "docs", "UI.md"));
    try expectEqualStrings("AGENTS.md", try site.normalise(allocator, "docs", "../AGENTS.md"));
    try expectEqualStrings("src/a.zig", try site.normalise(allocator, "docs", "./../src/./a.zig"));
    try std.testing.expectError(error.OutsideRepository, site.normalise(allocator, "docs", "../../etc/passwd"));
}

const fixture_sources = [_]site.Source{
    .{ .path = "README.md", .bytes = "# zigame\n\nStart with [the editor](docs/EDITOR.md#the-f1-sheet), [agents](AGENTS.md) and [the source](src/main.zig).\n" },
    .{ .path = "AGENTS.md", .bytes = "# zigame\n\nThe chrome is docs/EDITOR.md \u{2192} \"The chrome\"; `docs/EDITOR.md` too; docs/NOPE.md is not a page.\n" },
    .{ .path = "docs/EDITOR.md", .bytes = "# zigame \u{2014} Editor\n\n## The chrome\n\n## The F1 sheet\n\nSee [the vision](VISION.md), [back](../README.md), [a dir](../src/), [code](../src/main.zig#L3) and [up](#the-chrome).\n" },
    .{ .path = "docs/VISION.md", .bytes = "# zigame \u{2014} Vision\n\nA [broken anchor](EDITOR.md#no-such-heading), [a missing file](../src/gone.zig) and [an escape](../../outside.md).\n" },
    .{ .path = "docs/PROJECT_FORMAT.md", .bytes = "# zigame \u{2014} Project format\n\n" ++ site.components_begin ++ "\n| Component | What it is | Fields (type, default, range) |\n| --- | --- | --- |\n| `Transform` | Where it is | `position` vec3 |\n" ++ site.components_end ++ "\n" },
};

test "links resolve to pages, anchors and repository files; broken ones are named" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var repository: FakeRepository = .{ .files = &.{"src/main.zig"}, .directories = &.{"src"} };
    const built = try site.build(allocator, .{ .sources = &fixture_sources, .repository = repository.repository(), .ref = "v0.1.0", .engine = "0.1.0" });

    // Five sources and the generated component reference, in sidebar order.
    try expectEqual(@as(usize, 6), built.pages.len);
    try expectEqualStrings("index.html", built.pages[0].name);
    try expectEqualStrings("Editor", (try findPage(built, "editor.html")).nav_title);

    const index = findOutput(built, "index.html");
    try expect(std.mem.indexOf(u8, index, "href=\"editor.html#the-f1-sheet\"") != null);
    try expect(std.mem.indexOf(u8, index, "href=\"agents.html\"") != null);
    try expect(std.mem.indexOf(u8, index, "href=\"https://github.com/Lightning-Studio-Soft/zigame/blob/v0.1.0/src/main.zig\"") != null);
    try expect(std.mem.indexOf(u8, index, "engine 0.1.0") != null);

    const agents = findOutput(built, "agents.html");
    // A mention with a heading links to the heading; a code-span path to the page.
    try expect(std.mem.indexOf(u8, agents, "<a href=\"editor.html#the-chrome\">docs/EDITOR.md \u{2192} &quot;The chrome&quot;</a>") != null);
    try expect(std.mem.indexOf(u8, agents, "<a href=\"editor.html\"><code>docs/EDITOR.md</code></a>") != null);
    // A mention of a page that does not exist stays text.
    try expect(std.mem.indexOf(u8, agents, "docs/NOPE.md is not a page") != null);

    const editor = findOutput(built, "editor.html");
    try expect(std.mem.indexOf(u8, editor, "href=\"vision.html\"") != null);
    try expect(std.mem.indexOf(u8, editor, "href=\"index.html\"") != null);
    try expect(std.mem.indexOf(u8, editor, "href=\"https://github.com/Lightning-Studio-Soft/zigame/tree/v0.1.0/src\"") != null);
    try expect(std.mem.indexOf(u8, editor, "href=\"https://github.com/Lightning-Studio-Soft/zigame/blob/v0.1.0/src/main.zig#L3\"") != null);
    try expect(std.mem.indexOf(u8, editor, "aria-current=\"page\">Editor</a>") != null);

    // The component reference is the generated block, on its own page.
    const components = findOutput(built, "components.html");
    try expect(std.mem.indexOf(u8, components, "<code>Transform</code>") != null);

    // Rendering found the missing file and the escape…
    try expectEqual(@as(usize, 2), built.broken.len);
    try expectEqualStrings("../src/gone.zig", built.broken[0].href);
    try expectEqualStrings("../../outside.md", built.broken[1].href);
    try expectEqual(@as(usize, 3), built.repository_links);

    // …and the checker, over the output, finds the anchor that is not there.
    const checked = try site.check(allocator, built.outputs);
    var anchor_broken = false;
    for (checked.broken) |link| {
        if (std.mem.eql(u8, link.page, "vision.html") and std.mem.eql(u8, link.href, "editor.html#no-such-heading")) anchor_broken = true;
    }
    try expect(anchor_broken);
    try expect(checked.internal > 20);
}

test "a picture in the repository shows from GitHub's raw file, not its blob page; a missing one is broken" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var repository: FakeRepository = .{ .files = &.{ "docs/media/hero.png", "LICENSE" }, .directories = &.{ "docs", "docs/media" } };
    const sources = [_]site.Source{
        .{ .path = "README.md", .bytes = "# zigame\n\n![The editor](docs/media/hero.png)\n\n[![MIT](https://img.shields.io/badge/licence-MIT-blue)](LICENSE) ![gone](docs/media/gone.png)\n" },
        .{ .path = "docs/EDITOR.md", .bytes = "# zigame \u{2014} Editor\n\n![The editor](media/hero.png)\n" },
    };
    const built = try site.build(allocator, .{ .sources = &sources, .repository = repository.repository(), .ref = "v0.1.0" });

    const index = findOutput(built, "index.html");
    // A blob URL is GitHub's HTML page about the file: as an <img> it shows nothing.
    try expect(std.mem.indexOf(u8, index, "<img src=\"https://github.com/Lightning-Studio-Soft/zigame/raw/v0.1.0/docs/media/hero.png\" alt=\"The editor\">") != null);
    try expect(std.mem.indexOf(u8, findOutput(built, "editor.html"), "<img src=\"https://github.com/Lightning-Studio-Soft/zigame/raw/v0.1.0/docs/media/hero.png\"") != null);
    // A badge keeps its own address, and the link around it is still a link.
    try expect(std.mem.indexOf(u8, index, "<a href=\"https://github.com/Lightning-Studio-Soft/zigame/blob/v0.1.0/LICENSE\"><img src=\"https://img.shields.io/badge/licence-MIT-blue\" alt=\"MIT\"></a>") != null);
    try expectEqual(@as(usize, 1), built.broken.len);
    try expectEqualStrings("docs/media/gone.png", built.broken[0].href);
}

test "the checker fails a page or an anchor that is missing from the output, and passes the rest" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const outputs = [_]site.Output{
        .{ .name = "a.html", .bytes = "<h2 id=\"top\">x</h2><a href=\"#top\">ok</a><a href=\"b.html#here\">ok</a><a href=\"c.html\">no page</a><a href=\"b.html#gone\">no anchor</a><a href=\"https://x.test/\">ext</a><link href=\"style.css\">" },
        .{ .name = "b.html", .bytes = "<p id=\"here\">b</p>" },
        .{ .name = "style.css", .bytes = "body{}" },
    };
    const checked = try site.check(arena.allocator(), &outputs);
    try expectEqual(@as(usize, 2), checked.broken.len);
    try expectEqualStrings("c.html", checked.broken[0].href);
    try expectEqualStrings("b.html#gone", checked.broken[1].href);
    try expectEqual(@as(usize, 1), checked.external);
    try expectEqual(@as(usize, 5), checked.internal);
}

test "the repository's docs render — every docs/*.md a page — with no broken link or anchor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var sources: std.ArrayList(site.Source) = .empty;
    var docs_files: usize = 0;
    for (bundle.files) |file| {
        try sources.append(allocator, .{ .path = file.path, .bytes = file.bytes });
        if (std.mem.startsWith(u8, file.path, "docs/")) docs_files += 1;
    }
    // The bundle is every docs/*.md on disk (build.zig lists the folder) plus
    // the four root files. The folder is read again here: a build that went by
    // the list of an earlier one would leave out a document added since.
    try expect(docs_files >= 20);
    const folder_path = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(repo_paths.agents_md) orelse ".", "docs" });
    var folder = try std.Io.Dir.cwd().openDir(testing.io, folder_path, .{ .iterate = true });
    defer folder.close(testing.io);
    var entries = folder.iterate();
    while (try entries.next(testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".md")) continue;
        const bundled = for (bundle.files) |file| {
            if (std.mem.startsWith(u8, file.path, "docs/") and std.mem.eql(u8, file.path["docs/".len..], entry.name)) break true;
        } else false;
        if (!bundled) {
            std.debug.print("docs/{s} is in the folder and not in this build\n", .{entry.name});
            return error.DocumentNotBuilt;
        }
    }
    for ([_][]const u8{ "README.md", "AGENTS.md", "CHANGELOG.md", "CONTRIBUTING.md", "docs/EDITOR.md", "docs/SCRIPTING.md" }) |required| {
        const present = for (bundle.files) |file| {
            if (std.mem.eql(u8, file.path, required)) break true;
        } else false;
        if (!present) {
            std.debug.print("the docs bundle has no {s}\n", .{required});
            return error.MissingSource;
        }
    }

    const root = std.fs.path.dirname(repo_paths.agents_md) orelse ".";
    var repository: DiskRepository = .{ .root = root };
    const built = try site.build(allocator, .{ .sources = sources.items, .repository = repository.repository(), .engine = bundle.engine });

    // Every Markdown file is a page, and the component reference is one more.
    try expectEqual(sources.items.len + 1, built.pages.len);
    var docs_pages: usize = 0;
    for (built.pages) |page| {
        if (std.mem.startsWith(u8, page.source, "docs/")) docs_pages += 1;
        try expect(page.title.len > 0);
    }
    try expectEqual(docs_files, docs_pages);
    try expect(std.mem.indexOf(u8, findOutput(built, "components.html"), "<code>Transform</code>") != null);

    const checked = try site.check(allocator, built.outputs);
    for (built.broken) |link| std.debug.print("{s}: broken link {s}: {s}\n", .{ link.page, link.href, link.reason });
    for (checked.broken) |link| std.debug.print("{s}: broken link {s}: {s}\n", .{ link.page, link.href, link.reason });
    try expectEqual(@as(usize, 0), built.broken.len);
    try expectEqual(@as(usize, 0), checked.broken.len);
    // It checked something real: the sidebar alone links every page from every page.
    try expect(checked.internal > built.pages.len * built.pages.len);
}

/// AGENTS.md's budget. Every agent working in this repository reads the whole
/// file at the start of every call, so it is an index into docs/ plus the rules
/// every change needs; a subsystem's detail belongs in its own doc
/// (AGENTS.md → "Working agreements").
const agents_md_budget = 32 * 1024;

test "AGENTS.md stays an index: at most 32 KiB, the rest lives in docs/" {
    const agents = for (bundle.files) |file| {
        if (std.mem.eql(u8, file.path, "AGENTS.md")) break file.bytes;
    } else {
        std.debug.print("the docs bundle has no AGENTS.md\n", .{});
        return error.MissingSource;
    };
    if (agents.len > agents_md_budget) {
        std.debug.print(
            "AGENTS.md is {d} bytes, over its {d}-byte budget by {d}: move the detail into the subsystem's docs/*.md and leave AGENTS.md one index row or one rule\n",
            .{ agents.len, agents_md_budget, agents.len - agents_md_budget },
        );
        return error.AgentsMdOverBudget;
    }
}

fn findOutput(built: site.Site, name: []const u8) []const u8 {
    for (built.outputs) |output| {
        if (std.mem.eql(u8, output.name, name)) return output.bytes;
    }
    std.debug.print("no output named {s}\n", .{name});
    return "";
}

fn findPage(built: site.Site, name: []const u8) !site.Page {
    for (built.pages) |page| {
        if (std.mem.eql(u8, page.name, name)) return page;
    }
    std.debug.print("no page named {s}\n", .{name});
    return error.NoSuchPage;
}
