//! **Every JSON example in the engine's documents is one the engine reads.** A person and
//! the project's agent copy them as they are printed, so each component in them has the
//! fields its example names, with values they take: put onto the defaults the way a scene's
//! file is read (`scene/serialization.zig`).
//!
//! An example may be a part of a file: its components are found by their names wherever
//! they stand. One that is cut short (`"…": "…"`) is passed over.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const components = @import("../components/mod.zig");
const engine_docs = @import("engine_docs.zig");
const serialization = @import("../scene/serialization.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;

const allocator = std.testing.allocator;

/// The JSON blocks of a document, one after the other.
const Blocks = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    text: []const u8,
    line: usize = 0,

    const Block = struct { text: []const u8, line: usize };

    fn of(text: []const u8) Blocks {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n'), .text = text };
    }

    fn next(self: *Blocks) ?Block {
        while (self.lines.next()) |line| {
            self.line += 1;
            if (!isFence(line)) continue;
            const is_json = std.mem.endsWith(u8, std.mem.trimEnd(u8, line, " \r"), "```json");
            const from = @min(self.lines.index orelse self.text.len, self.text.len);
            const first = self.line + 1;
            var end = from;
            while (self.lines.next()) |inside| {
                self.line += 1;
                if (isFence(inside)) break;
                end = @min(self.lines.index orelse self.text.len, self.text.len);
            }
            if (is_json) return .{ .text = self.text[from..end], .line = first };
        }
        return null;
    }

    fn isFence(line: []const u8) bool {
        return std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "```");
    }
};

/// One past the quote that ends the words beginning at `open`; null when they do not end.
fn afterWords(text: []const u8, open: usize) ?usize {
    var at = open + 1;
    while (at < text.len) : (at += 1) switch (text[at]) {
        '\\' => at += 1,
        '"' => return at + 1,
        else => {},
    };
    return null;
}

/// One past the brace that closes the one at `open`; null when it is not closed.
fn afterObject(text: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var at = open;
    while (at < text.len) switch (text[at]) {
        '"' => at = afterWords(text, at) orelse return null,
        '{', '}' => {
            if (text[at] == '{') depth += 1 else depth -= 1;
            at += 1;
            if (depth == 0) return at;
        },
        else => at += 1,
    };
    return null;
}

const Examples = struct {
    registry: *const ComponentRegistry,
    read: usize = 0,
    refused: usize = 0,

    /// Every `"Name": { … }` of a block whose name is a component's.
    fn check(self: *Examples, doc: []const u8, block: Blocks.Block) !void {
        var at: usize = 0;
        while (std.mem.indexOfScalarPos(u8, block.text, at, '"')) |open| {
            at = afterWords(block.text, open) orelse return;
            const meta = self.registry.getMetaByName(block.text[open + 1 .. at - 1]) orelse continue;
            const colon = std.mem.indexOfNonePos(u8, block.text, at, " \r\n") orelse return;
            if (block.text[colon] != ':') continue;
            const from = std.mem.indexOfNonePos(u8, block.text, colon + 1, " \r\n") orelse return;
            if (block.text[from] != '{') continue;
            const line = block.line + std.mem.count(u8, block.text[0..open], "\n");
            const end = afterObject(block.text, from) orelse {
                std.debug.print("docs/{s}:{d}: the braces of this {s} do not close\n", .{ doc, line, meta.name });
                self.refused += 1;
                continue;
            };
            try self.put(doc, line, meta, block.text[from..end]);
        }
    }

    fn put(self: *Examples, doc: []const u8, line: usize, meta: *const component_meta.ComponentMeta, text: []const u8) !void {
        // The script says which fields a Script has beside its own.
        if (std.mem.indexOf(u8, text, "…") != null or std.mem.eql(u8, meta.name, "Script")) return;
        const bytes = try allocator.alignedAlloc(u8, .fromByteUnits(component_meta.max_component_alignment), meta.size);
        defer allocator.free(bytes);
        if (meta.default_bytes) |defaults| @memcpy(bytes, defaults) else @memset(bytes, 0);
        var diag = serialization.Diag{};
        self.read += 1;
        serialization.applyComponentJsonText(allocator, meta, bytes.ptr, text, &diag) catch |err| {
            std.debug.print("docs/{s}:{d}: {s} ({t})\n", .{ doc, line, diag.message(), err });
            self.refused += 1;
        };
    }
};

test "docs examples: every component in a JSON example has the fields it is given, with values they take" {
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var examples = Examples{ .registry = &registry };
    for (engine_docs.all) |*doc| {
        var blocks = Blocks.of(doc.bytes);
        while (blocks.next()) |block| try examples.check(doc.name, block);
    }
    try std.testing.expectEqual(@as(usize, 0), examples.refused);
    // There are ninety today, most of them on the screens' page.
    try std.testing.expect(examples.read > 70);
}

test "docs examples: a wrong name, a wrong word and an open brace are each found, where they stand" {
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var examples = Examples{ .registry = &registry };
    var blocks = Blocks.of(
        \\Words with "Button": { "text": "Play" } in them are no example.
        \\```lua
        \\x = { "Button": { "text": "Play" } }
        \\```
        \\```json
        \\{ "components": {
        \\  "Button": { "label": "Play {" },
        \\  "Panel": { "anchor": "right" } } }
        \\```
        \\  ```json
        \\  "Button": { "text": "Play" },
        \\  "Panel": { "anchor": "center_right" },
        \\  "Text": { "text": "…" }
        \\  "Bar": { "max": 3
        \\  ```
    );
    const good = blocks.next().?;
    try std.testing.expectEqual(@as(usize, 6), good.line);
    try examples.check("GOOD.md", good);
    try std.testing.expectEqual([2]usize{ 2, 0 }, .{ examples.read, examples.refused });
    const bad = blocks.next().?;
    try std.testing.expectEqual(@as(usize, 11), bad.line);
    try examples.check("BAD.md", bad);
    try std.testing.expectEqual([2]usize{ 4, 3 }, .{ examples.read, examples.refused });
    try std.testing.expect(blocks.next() == null);
}
