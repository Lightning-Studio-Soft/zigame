//! The Markdown renderer (`markdown.zig`), construct by construct, against
//! the HTML GitHub would produce for the same text.
const std = @import("std");
const markdown = @import("markdown.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

fn renderHtml(arena: std.mem.Allocator, source: []const u8) ![]const u8 {
    return (try markdown.render(arena, source, null)).html;
}

fn expectRendered(source: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const html = try renderHtml(arena.allocator(), source);
    try expectEqualStrings(expected, html);
}

fn expectContains(source: []const u8, needles: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const html = try renderHtml(arena.allocator(), source);
    for (needles) |needle| {
        if (std.mem.indexOf(u8, html, needle) == null) {
            std.debug.print("expected\n  {s}\nin\n{s}\n", .{ needle, html });
            return error.NotRendered;
        }
    }
}

test "headings carry GitHub's ids, duplicates numbered, the title is the first # heading" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try markdown.render(arena.allocator(),
        \\# zigame — Packaging
        \\
        \\## Phase 7 — Direct manipulation (8–10 agent-days)
        \\
        \\## `project.json`
        \\
        \\### The web game (D28)
        \\
        \\## Memory: who allocates what
        \\
        \\## Saves
        \\
        \\## Saves
        \\
        \\## The `t` DSL, *really* ##
    , null);
    try expectEqualStrings("zigame — Packaging", result.title);
    const ids = [_][]const u8{ "zigame--packaging", "phase-7--direct-manipulation-810-agent-days", "projectjson", "the-web-game-d28", "memory-who-allocates-what", "saves", "saves-1", "the-t-dsl-really" };
    try expectEqual(ids.len, result.headings.len);
    for (ids, result.headings) |id, heading| try expectEqualStrings(id, heading.id);
    try expectEqualStrings("The t DSL, really", result.headings[7].text);
    try expect(std.mem.indexOf(u8, result.html, "<h2 id=\"projectjson\"><a class=\"anchor\" href=\"#projectjson\" aria-hidden=\"true\">#</a><code>project.json</code></h2>") != null);
}

test "paragraphs, emphasis and strong follow the flanking rules, so snake_case stays text" {
    try expectRendered("A *b* and **c** and ***d*** and _e_.\n", "<p>A <em>b</em> and <strong>c</strong> and <em><strong>d</strong></em> and <em>e</em>.</p>\n");
    try expectRendered("forbidden_tool_names and 2 * 3 * 4 stay text\n", "<p>forbidden_tool_names and 2 * 3 * 4 stay text</p>\n");
    try expectRendered("**bold with `code * inside`** and ~~gone~~\n", "<p><strong>bold with <code>code * inside</code></strong> and <del>gone</del></p>\n");
    try expectRendered("a line\nthe next  \nafter a hard break\n", "<p>a line\nthe next<br>\nafter a hard break</p>\n");
}

test "code spans, escapes, entities and HTML: only the allow-list passes, everything else is text" {
    try expectRendered("`a <b> & c` and ``x ` y``\n", "<p><code>a &lt;b&gt; &amp; c</code> and <code>x ` y</code></p>\n");
    try expectRendered("\\*not em\\* and \\`not code\\`\n", "<p>*not em* and `not code`</p>\n");
    try expectRendered("a <json-object> b<br>c <kbd>F1</kbd> &amp; &copy; & d\n", "<p>a &lt;json-object&gt; b<br>c <kbd>F1</kbd> &amp; &copy; &amp; d</p>\n");
    try expectRendered("a code span `that wraps\nacross lines` joins\n", "<p>a code span <code>that wraps across lines</code> joins</p>\n");
    try expectRendered("<script>alert(1)</script>\n", "<p>&lt;script&gt;alert(1)&lt;/script&gt;</p>\n");
}

test "links: inline, reference, images, autolinks and bare URLs" {
    try expectRendered("[the docs](docs/UI.md#theme) and ![logo](a.png)\n", "<p><a href=\"docs/UI.md#theme\">the docs</a> and <img src=\"a.png\" alt=\"logo\"></p>\n");
    try expectRendered("See <https://ziglang.org> or https://example.com/a_(b). Done.\n", "<p>See <a href=\"https://ziglang.org\">https://ziglang.org</a> or <a href=\"https://example.com/a_(b)\">https://example.com/a_(b)</a>. Done.</p>\n");
    try expectRendered(
        \\## [Unreleased]
        \\
        \\[text][x] and [x] and [not a link]
        \\
        \\[Unreleased]: https://example.com/compare
        \\[x]: https://example.com/x
    ,
        \\<h2 id="unreleased"><a class="anchor" href="#unreleased" aria-hidden="true">#</a><a href="https://example.com/compare">Unreleased</a></h2>
        \\<p><a href="https://example.com/x">text</a> and <a href="https://example.com/x">x</a> and [not a link]</p>
        \\
    );
}

test "fenced and indented code keep their text exactly, escaped, with the language named" {
    try expectRendered(
        \\```zig
        \\const a = b < c; // *not* emphasis
        \\```
        \\
        \\    indented
        \\      more
    ,
        \\<pre><code class="language-zig">const a = b &lt; c; // *not* emphasis
        \\</code></pre>
        \\<pre><code>indented
        \\  more
        \\</code></pre>
        \\
    );
}

test "lists: tight, loose, nested, ordered from any number, and the roadmap's task boxes" {
    try expectRendered(
        \\- one
        \\- two
        \\  - nested
        \\- three
    ,
        \\<ul>
        \\<li>one</li>
        \\<li>two
        \\<ul>
        \\<li>nested</li>
        \\</ul>
        \\</li>
        \\<li>three</li>
        \\</ul>
        \\
    );
    try expectRendered("1. a\n\n2. b\n", "<ol>\n<li>\n<p>a</p>\n</li>\n<li>\n<p>b</p>\n</li>\n</ol>\n");
    try expectRendered("3. c\n4. d\n", "<ol start=\"3\">\n<li>c</li>\n<li>d</li>\n</ol>\n");
    try expectRendered(
        \\- [x] **Done.** It continues
        \\      on an indented line.
        \\- [ ] Todo
        \\- [~] In progress
    ,
        \\<ul>
        \\<li class="task"><input type="checkbox" disabled checked> <strong>Done.</strong> It continues
        \\on an indented line.</li>
        \\<li class="task"><input type="checkbox" disabled> Todo</li>
        \\<li class="task"><span class="task-wip" title="in progress">~</span> In progress</li>
        \\</ul>
        \\
    );
}

test "a list item holds a code fence and a paragraph after a blank line" {
    try expectContains(
        \\1. **Decides the kind.** From the extension.
        \\
        \\   ```
        \\   zigame asset . add x.png
        \\   ```
        \\
        \\   Then it copies.
        \\2. Next.
    , &.{ "<ol>", "<p><strong>Decides the kind.</strong> From the extension.</p>", "<pre><code>zigame asset . add x.png\n</code></pre>", "<p>Then it copies.</p>", "<p>Next.</p>" });
}

test "tables: alignment, escaped pipes, a pipe in a code span splits like GitHub, <br> in a cell" {
    try expectRendered(
        \\| Name | Kind | Size |
        \\| :--- | :---: | ---: |
        \\| `a\|b` | x<br>y | 3 |
        \\| short |
    ,
        \\<div class="table-wrap"><table>
        \\<thead>
        \\<tr><th style="text-align:left">Name</th><th style="text-align:center">Kind</th><th style="text-align:right">Size</th></tr>
        \\</thead>
        \\<tbody>
        \\<tr><td style="text-align:left"><code>a|b</code></td><td style="text-align:center">x<br>y</td><td style="text-align:right">3</td></tr>
        \\<tr><td style="text-align:left">short</td><td style="text-align:center"></td><td style="text-align:right"></td></tr>
        \\</tbody>
        \\</table></div>
        \\
    );
    // A thematic break right after a table ends the table.
    try expectContains("| a | b |\n| - | - |\n| 1 | 2 |\n---\n", &.{"<td>2</td></tr>\n</tbody>\n</table></div>\n<hr>"});
}

test "block quotes, thematic breaks and HTML comments" {
    try expectRendered("> **State:** quoted\n> and continued\nlazily\n\n---\n\n<!-- generated: x -->\nafter\n", "<blockquote>\n<p><strong>State:</strong> quoted\nand continued\nlazily</p>\n</blockquote>\n<hr>\n<p>after</p>\n");
}

test "slugs drop punctuation and symbols but keep letters, digits, - and _" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try expectEqualStrings("phase-7--direct-manipulation", try markdown.slugify(allocator, "Phase 7 — Direct manipulation"));
    try expectEqualStrings("docsuimd--theme", try markdown.slugify(allocator, "docs/UI.md → Theme"));
    try expectEqualStrings("max_bytes-and-café", try markdown.slugify(allocator, "max_bytes and Café"));
    try expectEqualStrings("whats-next", try markdown.slugify(allocator, "What's next…"));
}
