//! `imports <file>` and `importers <file>`: the import graph around one
//! file, and the layer it sits in (can the core tier reach it?).
const std = @import("std");
const cli = @import("cli.zig");
const names = @import("names.zig");
const reach_mod = @import("reach.zig");
const extract = @import("extract.zig");
const build_modules = @import("modules.zig");
const none = extract.none;

pub fn imports(ctx: cli.Context, query: []const u8) !void {
    const target = try cli.resolveOwnFile(ctx, query) orelse return;
    const file = ctx.index.files[target];
    var modules: std.ArrayList([]const u8) = .empty;
    var edges: std.ArrayList(usize) = .empty;
    for (file.outline.imports, 0..) |import, j| {
        if (file.targets[j] == none) {
            if (std.mem.endsWith(u8, import.path, ".zig") or std.mem.endsWith(u8, import.path, ".zon")) {
                try edges.append(ctx.arena, j);
            } else if (!contains(modules.items, import.path)) {
                try modules.append(ctx.arena, import.path);
            }
        } else try edges.append(ctx.arena, j);
    }
    const layer = try layerOf(ctx, target);
    if (ctx.options.json) {
        var json: std.json.Stringify = .{ .writer = ctx.out };
        try json.beginObject();
        try json.objectField("path");
        try json.write(file.path);
        try json.objectField("imports");
        try json.beginArray();
        for (edges.items[0..ctx.options.take(edges.items.len)]) |j| {
            const import = file.outline.imports[j];
            try json.write(.{ .line = import.line, .path = if (file.targets[j] != none) ctx.index.files[file.targets[j]].path else import.path, .context = import.context.label(), .code = try ctx.code(file.path, import.line, "@import") });
        }
        try json.endArray();
        try json.objectField("modules");
        try json.write(modules.items);
        try json.objectField("layer");
        try json.write(layer);
        try json.endObject();
        try ctx.out.writeByte('\n');
        return;
    }
    try ctx.out.print("imports {s}: {d} file{s}, modules: ", .{ file.path, edges.items.len, names.plural(edges.items.len) });
    for (modules.items, 0..) |m, i| try ctx.out.print("{s}{s}", .{ if (i == 0) "" else ", ", m });
    if (modules.items.len == 0) try ctx.out.writeAll("none");
    try ctx.out.writeByte('\n');
    const shown = ctx.options.take(edges.items.len);
    for (edges.items[0..shown]) |j| {
        const import = file.outline.imports[j];
        const path = if (file.targets[j] != none) ctx.index.files[file.targets[j]].path else import.path;
        try ctx.out.print("  {d}  {s}", .{ import.line, path });
        if (file.targets[j] == none) try ctx.out.writeAll("  (not in the index)");
        if (import.context != .decl) try ctx.out.print("  [{s}]", .{import.context.label()});
        try ctx.out.print("  {s}\n", .{try ctx.code(file.path, import.line, "@import")});
    }
    try cli.more(ctx, shown, edges.items.len, "  ");
    try ctx.out.print("{s}\n", .{layer});
}

pub fn importers(ctx: cli.Context, query: []const u8) !void {
    const target = try cli.resolveOwnFile(ctx, query) orelse return;
    const file = ctx.index.files[target];
    const pairs = try ctx.index.importers(ctx.arena, target);
    // `@import("zigame")` when build.zig makes the module from this file.
    const ByModule = struct { file: u32, import: u32, module: build_modules.Module };
    var by_module: std.ArrayList(ByModule) = .empty;
    for (try build_modules.list(ctx)) |m| {
        if (!std.mem.eql(u8, m.path, file.path)) continue;
        for (ctx.index.files, 0..) |from, fi| {
            for (from.outline.imports, from.targets, 0..) |import, t, j| {
                if (t == none and std.mem.eql(u8, import.path, m.name)) try by_module.append(ctx.arena, .{ .file = @intCast(fi), .import = @intCast(j), .module = m });
            }
        }
    }
    const total = pairs.len + by_module.items.len;
    const budget = ctx.options.budget(30);
    if (ctx.options.json) {
        var json: std.json.Stringify = .{ .writer = ctx.out };
        try json.beginObject();
        try json.objectField("path");
        try json.write(file.path);
        try json.objectField("importers");
        try json.beginArray();
        for (pairs[0..@min(pairs.len, budget)]) |pair| {
            const from = ctx.index.files[pair[0]];
            const import = from.outline.imports[pair[1]];
            try json.write(.{ .path = from.path, .line = import.line, .context = import.context.label(), .code = try ctx.code(from.path, import.line, "@import") });
        }
        for (by_module.items[0..@min(by_module.items.len, budget -| pairs.len)]) |b| {
            const from = ctx.index.files[b.file];
            const import = from.outline.imports[b.import];
            try json.write(.{ .path = from.path, .line = import.line, .context = import.context.label(), .code = try ctx.code(from.path, import.line, "@import"), .module = b.module.name });
        }
        try json.endArray();
        try json.objectField("total");
        try json.write(total);
        try json.objectField("files_searched");
        try json.write(ctx.index.files.len);
        try json.objectField("layer");
        try json.write(try layerOf(ctx, target));
        try json.endObject();
        try ctx.out.writeByte('\n');
        return;
    }
    const files = try cli.thousands(ctx.arena, ctx.index.files.len);
    if (total == 0) {
        try ctx.out.print("importers {s}: nobody imports it", .{file.path});
        const is_root = std.mem.indexOf(u8, ctx.source("build.zig") orelse "", file.path) != null;
        try ctx.out.writeAll(if (is_root) " (build.zig names it: a root)\n" else "\n");
        try ctx.out.print("complete: no @import in the {s} .zig files names it\n", .{files});
        return;
    }
    try ctx.out.print("importers {s}: {d}", .{ file.path, total });
    if (by_module.items.len > 0) try ctx.out.print(" ({d} by module name)", .{by_module.items.len});
    try ctx.out.writeByte('\n');
    var shown: usize = 0;
    for (pairs) |pair| {
        if (shown == budget) break;
        shown += 1;
        try importerLine(ctx, pair[0], pair[1], null);
    }
    for (by_module.items) |b| {
        if (shown == budget) break;
        shown += 1;
        try importerLine(ctx, b.file, b.import, b.module);
    }
    if (shown == total) {
        try ctx.out.print("complete: every @import of {s} in the {s} .zig files is above", .{ file.path, files });
    } else {
        try ctx.out.print("complete: {d} @imports of {s} in the {s} .zig files; {d} above, {d} held back (--all)", .{ total, file.path, files, shown, total - shown });
    }
    try ctx.out.writeAll(if (by_module.items.len > 0) ", by path and by module name\n" else "\n");
    try ctx.out.writeAll("cannot include: a module build.zig makes other than with b.path(\"…\") (a dependency's)\n");
    try ctx.out.print("{s}\n", .{try layerOf(ctx, target)});
}

/// `  path:line  owner  [block]  code`, and the module for an import by name.
fn importerLine(ctx: cli.Context, from_index: u32, import_index: u32, module: ?build_modules.Module) !void {
    const from = ctx.index.files[from_index];
    const import = from.outline.imports[import_index];
    try ctx.out.print("  {s}:{d}", .{ from.path, import.line });
    var label: []const u8 = "";
    if (import.owner != none) {
        const owner = from.outline.decls[import.owner];
        label = if (owner.kind.isTest()) try names.testLabel(ctx.arena, owner) else try names.qualifiedName(ctx.arena, from, import.owner);
        try ctx.out.print("  {s}", .{try cli.oneLine(ctx.arena, label, 56)});
    }
    if (import.context != .decl and !std.mem.eql(u8, label, import.context.label())) try ctx.out.print("  [{s}]", .{import.context.label()});
    if (module) |m| try ctx.out.print("  [module {s}, build.zig:{d}]", .{ m.name, m.line });
    try ctx.out.print("  {s}\n", .{try ctx.code(from.path, import.line, "@import")});
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |entry| if (std.mem.eql(u8, entry, item)) return true;
    return false;
}

/// "layer: core (src/core.zig → … → file)", or the widest layer that
/// reaches it, or none of them.
pub fn layerOf(ctx: cli.Context, target: u32) ![]const u8 {
    const layers = [_][2][]const u8{
        .{ "src/core.zig", "core" },
        .{ "src/scene_mod.zig", "scene_mod" },
        .{ "src/engine.zig", "engine" },
    };
    for (layers) |layer| {
        const root = ctx.index.find(layer[0]) orelse continue;
        const reach = try reach_mod.from(ctx.arena, ctx.index, root, .all);
        if (!reach.has(target)) continue;
        const chain = try reach.chain(ctx.arena, ctx.index, target);
        if (std.mem.eql(u8, layer[1], "core")) return std.fmt.allocPrint(ctx.arena, "layer: core ({s})", .{chain});
        if (std.mem.eql(u8, layer[1], "engine")) return std.fmt.allocPrint(ctx.arena, "layer: engine only (the core tier cannot reach it): {s}", .{chain});
        return std.fmt.allocPrint(ctx.arena, "layer: {s} (the core tier cannot reach it): {s}", .{ layer[1], chain });
    }
    // A binary's own file, or a tool's.
    return "layer: none (core.zig, scene_mod.zig and engine.zig do not reach it)";
}
