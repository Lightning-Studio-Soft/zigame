//! `cap <name>`: one capability's doors (AGENTS.md rule 3, src/ops/CLAUDE.md
//! "Adding a capability"): the `ops` function behind `api.Ops`, the MCP
//! tool's row and handler, the CLI command, the chat's `/` row, its line in
//! docs/COMMANDS.md, the tests that use it, and which door is missing. Any
//! door's name finds it: `set_theme`, `setTheme`, `/theme`, `zigame theme`.
const std = @import("std");
const Ast = std.zig.Ast;
const cli = @import("cli.zig");
const names = @import("names.zig");
const extract = @import("extract.zig");
const index_mod = @import("index.zig");
const none = extract.none;

const tools_prefix = "src/ops/api/tools_";
const slash_path = "src/editor/slash_commands.zig";
const usage_path = "src/cli/args.zig";
const commands_path = "src/cli/commands.zig";
const mcp_path = "src/mcp/tools.zig";
const ops_path = "src/ops/ops.zig";
const api_path = "src/ops/api.zig";
const commands_doc = "docs/COMMANDS.md";
const person_only_path = "src/ops/api/tool_table.zig";

/// A struct literal's string and bool fields: `.{ .name = "x", .tool = "y", .mutates = true }`.
const Init = struct {
    path: []const u8,
    line: u32,
    name: ?[]const u8 = null,
    tool: ?[]const u8 = null,
    syntax: ?[]const u8 = null,
    command: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    description: ?[]const u8 = null,
    mutates: bool = false,
    asks: bool = false,
};

fn structInits(ctx: cli.Context, path: []const u8) ![]Init {
    const source = ctx.source(path) orelse return &.{};
    var tree = try Ast.parse(ctx.arena, source, .{});
    const lines = try extract.Lines.init(ctx.arena, source);
    var list: std.ArrayList(Init) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [2]Ast.Node.Index = undefined;
        const init = tree.fullStructInit(&buffer, node) orelse continue;
        var item: Init = .{ .path = path, .line = lines.lineOf(tree.tokenStart(tree.firstToken(node))) };
        var any = false;
        for (init.ast.fields) |field| {
            const first = tree.firstToken(field);
            if (first < 3 or tree.tokenTag(first - 1) != .equal or tree.tokenTag(first - 2) != .identifier) continue;
            const key = tree.tokenSlice(first - 2);
            // A tool's description joined with `++`, over several lines, or
            // built at compile time is still a tool's row (round fixes11: a
            // `/` row naming such a tool crashed `cap`).
            if (std.mem.eql(u8, key, "description") and tree.nodeTag(field) != .string_literal) {
                item.description = try joinedString(ctx.arena, &tree, field, null) orelse computed_description;
                any = true;
                continue;
            }
            // So is a usage line that names a list by its constant.
            if (std.mem.eql(u8, key, "syntax") and tree.nodeTag(field) == .array_cat) {
                item.syntax = try joinedString(ctx.arena, &tree, field, "…");
                any = true;
                continue;
            }
            switch (tree.nodeTag(field)) {
                .string_literal => {
                    const literal = tree.tokenSlice(tree.nodeMainToken(field));
                    const value = literal[1 .. literal.len - 1];
                    inline for (.{ "name", "tool", "syntax", "reason", "description", "command" }) |wanted| {
                        if (std.mem.eql(u8, key, wanted)) {
                            @field(item, wanted) = value;
                            any = true;
                        }
                    }
                },
                .identifier => {
                    const is_true = std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(field)), "true");
                    if (std.mem.eql(u8, key, "mutates")) item.mutates = is_true;
                    if (std.mem.eql(u8, key, "requires_user_interaction")) item.asks = is_true;
                },
                else => {},
            }
        }
        if (any) try list.append(ctx.arena, item);
    }
    return list.items;
}

/// What `cap` says of a description it cannot read from the source.
const computed_description = "(a description built at compile time)";

/// What `cap` says of a tool a `/` row or a usage line names that no tool
/// row has (a typo, or a row it cannot read): that one is skipped.
const no_row_note = "a door names this tool, but no row in " ++ tools_prefix ++ "*.zig does: skipped";

/// The text of string literals joined with `++` (`"a " ++ "b"`) or of a
/// `\\` literal, as written (escapes kept, like a plain literal's). For
/// anything else `unread` stands there, or the whole is null without one.
fn joinedString(arena: std.mem.Allocator, tree: *const Ast, node: Ast.Node.Index, unread: ?[]const u8) !?[]const u8 {
    switch (tree.nodeTag(node)) {
        .string_literal => {
            const literal = tree.tokenSlice(tree.nodeMainToken(node));
            return literal[1 .. literal.len - 1];
        },
        .multiline_string_literal => {
            const first, const last = tree.nodeData(node).token_and_token;
            var text: std.ArrayList(u8) = .empty;
            var token = first;
            while (token <= last) : (token += 1) {
                const line = std.mem.trimEnd(u8, tree.tokenSlice(token), "\r\n");
                if (token != first) try text.append(arena, '\n');
                try text.appendSlice(arena, line["\\\\".len..]);
            }
            return text.items;
        },
        .array_cat => {
            const left, const right = tree.nodeData(node).node_and_node;
            const head = try joinedString(arena, tree, left, unread) orelse return null;
            const tail = try joinedString(arena, tree, right, unread) orelse return null;
            return try std.mem.concat(arena, u8, &.{ head, tail });
        },
        else => return unread,
    }
}

const Tables = struct {
    tools: []Init,
    slash: []Init,
    usage: []Init,
    /// `forbidden_tool_names`: capabilities that are the person's alone, never MCP tools.
    person_only: []const Init,
};

fn loadTables(ctx: cli.Context) !Tables {
    var tools: std.ArrayList(Init) = .empty;
    for (ctx.index.files) |file| {
        if (!std.mem.startsWith(u8, file.path, tools_prefix)) continue;
        for (try structInits(ctx, file.path)) |init| {
            if (init.name != null and init.description != null) try tools.append(ctx.arena, init);
        }
    }
    // The `/` rows, and the built-in doors (`.{ .tool = "undo", .command = "undo" }`).
    const slash = try structInits(ctx, slash_path);
    for (slash) |*row| {
        if (row.name == null) row.name = row.command;
    }
    return .{ .tools = tools.items, .slash = slash, .usage = try structInits(ctx, usage_path), .person_only = try personOnly(ctx) };
}

/// The strings of `pub const forbidden_tool_names = [_][]const u8{ … }`.
fn personOnly(ctx: cli.Context) ![]const Init {
    const source = ctx.source(person_only_path) orelse return &.{};
    var tree = try Ast.parse(ctx.arena, source, .{});
    const lines = try extract.Lines.init(ctx.arena, source);
    var list: std.ArrayList(Init) = .empty;
    const count: u32 = @intCast(tree.tokens.len);
    var t: u32 = 0;
    while (t < count and !(tree.tokenTag(t) == .identifier and std.mem.eql(u8, tree.tokenSlice(t), "forbidden_tool_names"))) t += 1;
    while (t < count and tree.tokenTag(t) != .l_brace) t += 1;
    while (t < count and tree.tokenTag(t) != .r_brace) : (t += 1) {
        if (tree.tokenTag(t) != .string_literal) continue;
        const literal = tree.tokenSlice(t);
        try list.append(ctx.arena, .{ .path = person_only_path, .line = lines.lineOf(tree.tokenStart(t)), .name = literal[1 .. literal.len - 1] });
    }
    return list.items;
}

fn findTool(tables: Tables, name: []const u8) ?Init {
    for (tables.tools) |tool| if (std.mem.eql(u8, tool.name.?, name)) return tool;
    for (tables.person_only) |entry| if (std.mem.eql(u8, entry.name.?, name)) return entry;
    return null;
}

fn isPersonOnly(tool: Init) bool {
    return tool.description == null;
}

pub fn snakeToCamel(arena: std.mem.Allocator, snake: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var upper = false;
    for (snake) |c| {
        if (c == '_') {
            upper = true;
            continue;
        }
        try out.append(arena, if (upper) std.ascii.toUpper(c) else c);
        upper = false;
    }
    return out.items;
}

pub fn camelToSnake(arena: std.mem.Allocator, camel: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (camel) |c| {
        if (std.ascii.isUpper(c)) {
            if (out.items.len > 0) try out.append(arena, '_');
            try out.append(arena, std.ascii.toLower(c));
        } else try out.append(arena, c);
    }
    return out.items;
}

pub fn cap(ctx: cli.Context, raw_query: []const u8) !void {
    const query = std.mem.trim(u8, raw_query, " \"");
    const tables = try loadTables(ctx);
    var found: std.ArrayList([]const u8) = .empty;

    // The door the name was given by is tried first, then the others.
    const Door = enum { cli, slash, tool };
    const order: [3]Door, const word = if (std.mem.startsWith(u8, query, "zigame "))
        .{ .{ .cli, .tool, .slash }, std.mem.trim(u8, query["zigame ".len..], " ") }
    else if (std.mem.startsWith(u8, query, "/"))
        .{ .{ .slash, .tool, .cli }, query[1..] }
    else
        .{ .{ .tool, .slash, .cli }, query };
    for (order) |door| {
        if (found.items.len > 0) break;
        switch (door) {
            .cli => try cliTools(ctx, tables, word, &found),
            .slash => try slashTools(tables, word, &found, ctx),
            .tool => {
                const snake = try camelToSnake(ctx.arena, word);
                for ([_][]const u8{ word, snake }) |candidate| {
                    if (findTool(tables, candidate) != null) {
                        try addTool(ctx, &found, candidate);
                        break;
                    }
                }
            },
        }
    }
    if (found.items.len == 0) {
        if (try commandWithoutTool(ctx, tables, word)) return;
        return nearest(ctx, tables, query);
    }
    const shown = @min(found.items.len, if (ctx.options.all) found.items.len else 4);
    if (ctx.options.json) {
        var json: std.json.Stringify = .{ .writer = ctx.out };
        try json.beginArray();
        for (found.items[0..shown]) |tool| {
            if (findTool(tables, tool)) |row| {
                try writeDoors(ctx, tables, row, &json);
            } else try json.write(.{ .tool = tool, .skipped = no_row_note });
        }
        try json.endArray();
        try ctx.out.writeByte('\n');
        return;
    }
    for (found.items[0..shown]) |tool| {
        if (findTool(tables, tool)) |row| {
            try writeDoors(ctx, tables, row, null);
        } else try ctx.out.print("cap {s}: {s}\n", .{ tool, no_row_note });
    }
    if (found.items.len > shown) try ctx.out.print("… {d} more tools behind that door (--all)\n", .{found.items.len - shown});
}

/// `zigame new`: a command that exists but backs no tool. Prints its door and
/// returns true; false when there is no such command.
fn commandWithoutTool(ctx: cli.Context, tables: Tables, phrase: []const u8) !bool {
    const word = phrase[0 .. std.mem.indexOfScalar(u8, phrase, ' ') orelse phrase.len];
    var lines: std.ArrayList([]const u8) = .empty;
    for (tables.usage) |line| {
        const syntax = line.syntax orelse continue;
        if (commandWord(syntax)) |w| if (std.mem.eql(u8, w, word)) try lines.append(ctx.arena, syntax);
    }
    const handlers = try handlersOfCommand(ctx, word);
    if (lines.items.len == 0 and handlers.len == 0) return false;
    if (ctx.options.json) {
        var json: std.json.Stringify = .{ .writer = ctx.out };
        try json.write(.{ .command = word, .cli = lines.items, .tool = null, .missing = .{"mcp"} });
        try ctx.out.writeByte('\n');
        return true;
    }
    try ctx.out.print("cap zigame {s}: a CLI command with no MCP tool (no usage line names one; its handler calls no tool's op)\n", .{word});
    const shown = @min(lines.items.len, if (ctx.options.all) lines.items.len else 3);
    for (lines.items[0..shown], 0..) |syntax, i| try ctx.out.print("  {s}{s}\n", .{ if (i == 0) "cli   " else "      ", syntax });
    if (lines.items.len > shown) try ctx.out.print("        … {d} more lines\n", .{lines.items.len - shown});
    for (handlers[0..@min(handlers.len, 2)]) |handler| {
        try ctx.out.print("  {s}handler {s}\n", .{ if (lines.items.len == 0) "cli   " else "      ", try refText(ctx, handler) });
    }
    try ctx.out.writeAll("  missing: mcp\n");
    return true;
}

fn addTool(ctx: cli.Context, found: *std.ArrayList([]const u8), tool: []const u8) !void {
    for (found.items) |existing| if (std.mem.eql(u8, existing, tool)) return;
    try found.append(ctx.arena, tool);
}

fn slashTools(tables: Tables, name: []const u8, found: *std.ArrayList([]const u8), ctx: cli.Context) !void {
    for (tables.slash) |row| {
        if (row.name == null or row.tool == null) continue;
        if (std.mem.eql(u8, row.name.?, name)) try addTool(ctx, found, row.tool.?);
    }
}

/// The tools a `zigame <word>` command is the door of: usage lines that name
/// a tool, and the `api.Ops` calls its handler makes.
fn cliTools(ctx: cli.Context, tables: Tables, phrase: []const u8, found: *std.ArrayList([]const u8)) !void {
    const word_end = std.mem.indexOfScalar(u8, phrase, ' ') orelse phrase.len;
    const word = phrase[0..word_end];
    for (tables.usage) |line| {
        const syntax = line.syntax orelse continue;
        const tool = line.tool orelse continue;
        if (commandWord(syntax)) |w| if (std.mem.eql(u8, w, word)) try addTool(ctx, found, tool);
    }
    for (try handlersOfCommand(ctx, word)) |handler| {
        const file = ctx.index.files[handler.file];
        const decl = file.outline.decls[handler.decl];
        const source = ctx.source(file.path) orelse continue;
        var tokenizer = std.zig.Tokenizer.init(source);
        var line: u32 = 1;
        var scanned: usize = 0;
        var previous: std.zig.Token.Tag = .invalid;
        var pending: ?[]const u8 = null;
        while (true) {
            const token = tokenizer.next();
            if (token.tag == .eof) break;
            defer previous = token.tag;
            line += @intCast(std.mem.count(u8, source[scanned..token.loc.start], "\n"));
            scanned = token.loc.start;
            if (line < decl.line) continue;
            if (line > decl.end_line) break;
            if (pending) |callee| {
                pending = null;
                if (token.tag == .l_paren) {
                    const snake = try camelToSnake(ctx.arena, callee);
                    if (findTool(tables, snake) != null) try addTool(ctx, found, snake);
                }
            }
            if (token.tag == .identifier and previous == .period) pending = source[token.loc.start..token.loc.end];
        }
    }
}

/// `zigame theme <dir> set` → `theme`.
fn commandWord(syntax: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, syntax, "zigame ")) return null;
    const rest = syntax["zigame ".len..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len];
}

/// `.theme => return settings_commands.runTheme(…)` in commands.zig: the fn
/// each prong for `word` calls.
fn handlersOfCommand(ctx: cli.Context, word: []const u8) ![]names.Ref {
    const literal = try ctx.arena.dupe(u8, word);
    std.mem.replaceScalar(u8, literal, '-', '_');
    var list: std.ArrayList(names.Ref) = .empty;
    for (try prongCalls(ctx, commands_path, literal)) |call| {
        if (try resolveCall(ctx, commands_path, call)) |ref| try list.append(ctx.arena, ref);
    }
    return list.items;
}

const Call = struct { alias: ?[]const u8, func: []const u8 };

/// In a `switch`: the calls the prong `.literal =>` makes, `alias.func(` or `func(`.
fn prongCalls(ctx: cli.Context, path: []const u8, literal: []const u8) ![]Call {
    const source = ctx.source(path) orelse return &.{};
    var tree = try Ast.parse(ctx.arena, source, .{});
    var list: std.ArrayList(Call) = .empty;
    const count: u32 = @intCast(tree.tokens.len);
    var t: u32 = 1;
    while (t + 1 < count) : (t += 1) {
        if (tree.tokenTag(t) != .identifier or tree.tokenTag(t - 1) != .period) continue;
        if (!std.mem.eql(u8, identName(tree.tokenSlice(t)), literal)) continue;
        // `.a, .b =>`: skip the other values of the same prong.
        var at = t + 1;
        while (at + 2 < count and tree.tokenTag(at) == .comma and tree.tokenTag(at + 1) == .period) at += 3;
        if (tree.tokenTag(at) == .comma) at += 1;
        if (tree.tokenTag(at) != .equal_angle_bracket_right) continue;
        // The first call within the prong's next few tokens.
        var k = at + 1;
        const end = @min(count, at + 16);
        while (k + 1 < end) : (k += 1) {
            if (tree.tokenTag(k) == .comma or tree.tokenTag(k) == .r_brace) break;
            if (tree.tokenTag(k) != .identifier or tree.tokenTag(k + 1) != .l_paren) continue;
            const alias = if (k >= 2 and tree.tokenTag(k - 1) == .period and tree.tokenTag(k - 2) == .identifier) tree.tokenSlice(k - 2) else null;
            try list.append(ctx.arena, .{ .alias = alias, .func = tree.tokenSlice(k) });
            break;
        }
    }
    return list.items;
}

/// `settings_tools.setTheme` called from `path`: the fn it names.
fn resolveCall(ctx: cli.Context, path: []const u8, call: Call) !?names.Ref {
    const file_index = ctx.index.find(path) orelse return null;
    const file = ctx.index.files[file_index];
    if (call.alias) |alias| {
        const decl = names.lookupScoped(file, none, alias) orelse return null;
        const target = names.importTarget(ctx, file_index, decl) orelse return null;
        const func = names.lookupScoped(ctx.index.files[target], none, call.func) orelse return null;
        return .{ .file = target, .decl = func };
    }
    const func = names.lookupScoped(file, none, call.func) orelse return null;
    return .{ .file = file_index, .decl = func };
}

/// `.setTheme = settings_ops.opSetTheme` in ops.zig's vtable.
fn opImplementation(ctx: cli.Context, camel: []const u8) !?names.Ref {
    const source = ctx.source(ops_path) orelse return null;
    var tree = try Ast.parse(ctx.arena, source, .{});
    const count: u32 = @intCast(tree.tokens.len);
    var t: u32 = 1;
    while (t + 4 < count) : (t += 1) {
        if (tree.tokenTag(t - 1) != .period or tree.tokenTag(t) != .identifier) continue;
        if (!std.mem.eql(u8, tree.tokenSlice(t), camel)) continue;
        if (tree.tokenTag(t + 1) != .equal or tree.tokenTag(t + 2) != .identifier) continue;
        const call: Call = if (tree.tokenTag(t + 3) == .period and tree.tokenTag(t + 4) == .identifier)
            .{ .alias = tree.tokenSlice(t + 2), .func = tree.tokenSlice(t + 4) }
        else
            .{ .alias = null, .func = tree.tokenSlice(t + 2) };
        if (try resolveCall(ctx, ops_path, call)) |ref| return ref;
    }
    return null;
}

/// The first `.method(` in `handler`'s body that is an `api.Ops` method.
fn opCalledBy(ctx: cli.Context, handler: names.Ref) !?[]const u8 {
    const file = ctx.index.files[handler.file];
    const decl = file.outline.decls[handler.decl];
    const source = ctx.source(file.path) orelse return null;
    var tokenizer = std.zig.Tokenizer.init(source);
    var line: u32 = 1;
    var scanned: usize = 0;
    var previous: std.zig.Token.Tag = .invalid;
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) return null;
        defer previous = token.tag;
        line += @intCast(std.mem.count(u8, source[scanned..token.loc.start], "\n"));
        scanned = token.loc.start;
        if (line <= decl.line) continue;
        if (line > decl.end_line) return null;
        if (token.tag != .identifier or previous != .period) continue;
        if (token.loc.end >= source.len or source[token.loc.end] != '(') continue;
        const method = source[token.loc.start..token.loc.end];
        if (apiMethod(ctx, method) != null) return method;
    }
}

/// `pub fn setTheme` inside `Ops` in api.zig.
fn apiMethod(ctx: cli.Context, camel: []const u8) ?names.Ref {
    const file_index = ctx.index.find(api_path) orelse return null;
    const file = ctx.index.files[file_index];
    for (file.outline.decls, 0..) |decl, i| {
        if (decl.kind != .function or !std.mem.eql(u8, decl.name, camel) or decl.parent == none) continue;
        if (!std.mem.eql(u8, file.outline.decls[decl.parent].name, "Ops")) continue;
        return .{ .file = file_index, .decl = @intCast(i) };
    }
    return null;
}

/// The src/cli fns that call `.camel(`, and the command words that reach them.
const CliDoor = struct { handler: names.Ref, words: []const []const u8 };

fn cliDoors(ctx: cli.Context, camel: []const u8) ![]CliDoor {
    var doors: std.ArrayList(CliDoor) = .empty;
    const found = try names.mentions(ctx, camel);
    for (found) |m| {
        const file = ctx.index.files[m.file];
        // commands.zig dispatches to handlers; the handlers call the ops.
        if (!std.mem.startsWith(u8, file.path, "src/cli/") or std.mem.eql(u8, file.path, commands_path) or m.in_test or m.form != .method_call) continue;
        var at = m.within orelse continue;
        while (file.outline.decls[at].kind != .function and file.outline.decls[at].parent != none) at = file.outline.decls[at].parent;
        if (file.outline.decls[at].kind != .function) continue;
        const ref: names.Ref = .{ .file = m.file, .decl = at };
        var seen = false;
        for (doors.items) |door| seen = seen or (door.handler.file == ref.file and door.handler.decl == ref.decl);
        if (seen) continue;
        try doors.append(ctx.arena, .{ .handler = ref, .words = try commandsCalling(ctx, ref) });
    }
    return doors.items;
}

/// The `zigame` words whose prong in commands.zig calls `handler`, directly
/// or through one more fn in src/cli.
fn commandsCalling(ctx: cli.Context, handler: names.Ref) ![]const []const u8 {
    const name = ctx.index.files[handler.file].outline.decls[handler.decl].name;
    var words: std.ArrayList([]const u8) = .empty;
    try proneWords(ctx, name, &words);
    if (words.items.len > 0) return words.items;
    // One hop: a src/cli fn that calls it.
    for (try names.mentions(ctx, name)) |m| {
        const file = ctx.index.files[m.file];
        if (!std.mem.startsWith(u8, file.path, "src/cli/") or m.in_test) continue;
        const within = m.within orelse continue;
        const caller = file.outline.decls[within];
        if (caller.kind != .function or std.mem.eql(u8, caller.name, name)) continue;
        try proneWords(ctx, caller.name, &words);
    }
    return words.items;
}

/// The prongs of commands.zig whose call is `func`: their command words.
fn proneWords(ctx: cli.Context, func: []const u8, words: *std.ArrayList([]const u8)) !void {
    const source = ctx.source(commands_path) orelse return;
    var tree = try Ast.parse(ctx.arena, source, .{});
    const count: u32 = @intCast(tree.tokens.len);
    var t: u32 = 1;
    while (t + 1 < count) : (t += 1) {
        if (tree.tokenTag(t) != .equal_angle_bracket_right) continue;
        // `.word =>` (the last value of the prong).
        if (tree.tokenTag(t - 1) != .identifier or t < 2 or tree.tokenTag(t - 2) != .period) continue;
        const word = identName(tree.tokenSlice(t - 1));
        var k = t + 1;
        const end = @min(count, t + 16);
        while (k + 1 < end) : (k += 1) {
            if (tree.tokenTag(k) == .comma or tree.tokenTag(k) == .r_brace) break;
            if (tree.tokenTag(k) != .identifier or tree.tokenTag(k + 1) != .l_paren) continue;
            if (std.mem.eql(u8, tree.tokenSlice(k), func)) {
                const spelled = try ctx.arena.dupe(u8, word);
                std.mem.replaceScalar(u8, spelled, '_', '-');
                var dup = false;
                for (words.items) |w| dup = dup or std.mem.eql(u8, w, spelled);
                if (!dup) try words.append(ctx.arena, spelled);
            }
            break;
        }
    }
}

fn refText(ctx: cli.Context, ref: names.Ref) ![]const u8 {
    const file = ctx.index.files[ref.file];
    const decl = file.outline.decls[ref.decl];
    return std.fmt.allocPrint(ctx.arena, "{s}:{d}  {s}", .{ file.path, decl.line, try names.qualifiedName(ctx.arena, file, ref.decl) });
}

/// A usage line up to its first option: `zigame scene <dir> ragdoll`.
fn usageHead(syntax: []const u8) []const u8 {
    var end = syntax.len;
    for ([_][]const u8{ " [", " --" }) |stop| {
        if (std.mem.indexOf(u8, syntax, stop)) |i| end = @min(end, i);
    }
    return std.mem.trimEnd(u8, syntax[0..end], " ");
}

/// Does `line` hold `word` with no identifier character on either side?
fn hasWord(line: []const u8, word: []const u8) bool {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, line, at, word)) |start| {
        const end = start + word.len;
        at = start + 1;
        const before_ok = start == 0 or !(std.ascii.isAlphanumeric(line[start - 1]) or line[start - 1] == '_');
        const after_ok = end >= line.len or !(std.ascii.isAlphanumeric(line[end]) or line[end] == '_');
        if (before_ok and after_ok) return true;
    }
    return false;
}

fn writeDoors(ctx: cli.Context, tables: Tables, tool: Init, json: ?*std.json.Stringify) !void {
    const name = tool.name.?;
    const camel = try snakeToCamel(ctx.arena, name);
    var missing: std.ArrayList([]const u8) = .empty;

    var mcp_handler: ?names.Ref = null;
    for (try prongCalls(ctx, mcp_path, name)) |call| {
        mcp_handler = try resolveCall(ctx, mcp_path, call);
        if (mcp_handler != null) break;
    }

    // The op: `api.Ops.<camel>`, else the Ops method the MCP handler calls
    // (`play` → `ctx.ops.setPlayState(`).
    var op_name = camel;
    var api = apiMethod(ctx, camel);
    if (api == null) {
        if (mcp_handler) |handler| {
            if (try opCalledBy(ctx, handler)) |called| {
                op_name = called;
                api = apiMethod(ctx, called);
            }
        }
    }
    const op = try opImplementation(ctx, op_name);
    if (op == null and api == null) try missing.append(ctx.arena, "op");

    // The CLI: usage lines naming the tool or spelling its name as the
    // command (`zigame undo`), and the commands whose handler calls the op.
    var usage: std.ArrayList([]const u8) = .empty;
    const dashed = try ctx.arena.dupe(u8, name);
    std.mem.replaceScalar(u8, dashed, '_', '-');
    for (tables.usage) |line| {
        const syntax = line.syntax orelse continue;
        const names_tool = line.tool != null and std.mem.eql(u8, line.tool.?, name);
        const same_word = line.tool == null and if (commandWord(syntax)) |w| std.mem.eql(u8, w, dashed) else false;
        if (names_tool or same_word) try usage.append(ctx.arena, syntax);
    }
    // By the tool's own name: an op shared by several tools (`setPlayState`) would
    // name every command that calls it.
    const doors = try cliDoors(ctx, camel);
    var words: std.ArrayList([]const u8) = .empty;
    for (usage.items) |syntax| if (commandWord(syntax)) |w| {
        if (!contains(words.items, w)) try words.append(ctx.arena, w);
    };
    for (doors) |door| {
        for (door.words) |w| {
            var dup = false;
            for (words.items) |e| dup = dup or std.mem.eql(u8, e, w);
            if (!dup) try words.append(ctx.arena, w);
        }
    }
    // Every usage line of those commands, the ones naming a word of the tool's name first.
    var command_lines: std.ArrayList([]const u8) = .empty;
    for (tables.usage) |line| {
        const syntax = line.syntax orelse continue;
        const w = commandWord(syntax) orelse continue;
        for (words.items) |word| {
            if (std.mem.eql(u8, w, word) and !contains(command_lines.items, syntax)) try command_lines.append(ctx.arena, syntax);
        }
    }
    std.mem.sort([]const u8, command_lines.items, ToolWords{ .tool = name }, ToolWords.less);
    if (command_lines.items.len == 0 and doors.len == 0) try missing.append(ctx.arena, "cli");

    var slash: std.ArrayList(Init) = .empty;
    var excluded: ?Init = null;
    for (tables.slash) |row| {
        if (row.tool == null or !std.mem.eql(u8, row.tool.?, name)) continue;
        if (row.name != null) try slash.append(ctx.arena, row);
        if (row.reason != null) excluded = row;
    }
    if (slash.items.len == 0 and excluded == null) try missing.append(ctx.arena, "/ row");

    // docs/COMMANDS.md: the lines naming the tool or one of its commands; the
    // one shown is the command's own (its usage line as written, up to the
    // first option), else the first naming the tool, else the first naming
    // the command.
    var doc_first: u32 = 0;
    var doc_score: usize = 0;
    var doc_text: []const u8 = "";
    var doc_count: u32 = 0;
    if (ctx.readText(commands_doc)) |text| {
        var spelled: std.ArrayList([]const u8) = .empty;
        for (words.items) |w| try spelled.append(ctx.arena, try std.fmt.allocPrint(ctx.arena, "zigame {s}", .{w}));
        var lines = std.mem.splitScalar(u8, text, '\n');
        var line_no: u32 = 0;
        while (lines.next()) |line| {
            line_no += 1;
            var line_score: usize = 0;
            for (command_lines.items[0..@min(command_lines.items.len, 3)], 0..) |syntax, i| {
                if (std.mem.indexOf(u8, line, usageHead(syntax)) != null) line_score = @max(line_score, 10 - i);
            }
            if (line_score == 0 and hasWord(line, name)) line_score = 2;
            if (line_score == 0) for (spelled.items) |s| {
                if (hasWord(line, s)) line_score = 1;
            };
            if (line_score == 0) continue;
            doc_count += 1;
            if (line_score > doc_score) {
                doc_score = line_score;
                doc_first = line_no;
                doc_text = line;
            }
        }
    }
    if (doc_count == 0) try missing.append(ctx.arena, "docs");

    // Tests: files whose tests use the op or name the tool.
    const TestFile = struct { path: []const u8, count: u32 };
    var test_files: std.ArrayList(TestFile) = .empty;
    for ([_][]const u8{ camel, name }, 0..) |needle, pass| {
        if (pass == 1 and std.mem.eql(u8, camel, name)) break;
        for (try names.mentions(ctx, needle)) |m| {
            // A call of the op (`session.setTheme(`) or the tool by name (`"set_theme"`);
            // the graph tool's own fixtures are not tests of the capability.
            if (!m.in_test or (m.form != .method_call and m.form != .string)) continue;
            if (std.mem.startsWith(u8, ctx.index.files[m.file].path, "tools/code_graph/")) continue;
            const path = ctx.index.files[m.file].path;
            var counted = false;
            for (test_files.items) |*tf| {
                if (std.mem.eql(u8, tf.path, path)) {
                    tf.count += 1;
                    counted = true;
                }
            }
            if (!counted) try test_files.append(ctx.arena, .{ .path = path, .count = 1 });
        }
    }
    std.mem.sort(TestFile, test_files.items, {}, struct {
        fn less(_: void, a: TestFile, b: TestFile) bool {
            return a.count > b.count or (a.count == b.count and std.mem.lessThan(u8, a.path, b.path));
        }
    }.less);
    if (test_files.items.len == 0) try missing.append(ctx.arena, "tests");

    if (json) |j| {
        try j.beginObject();
        try j.objectField("tool");
        try j.write(name);
        try j.objectField("row");
        try j.write(.{ .path = tool.path, .line = tool.line, .mutates = tool.mutates, .asks = tool.asks });
        try j.objectField("op");
        try j.write(if (op) |r| try refText(ctx, r) else null);
        try j.objectField("api");
        try j.write(if (api) |r| try refText(ctx, r) else null);
        try j.objectField("mcp_handler");
        try j.write(if (mcp_handler) |r| try refText(ctx, r) else null);
        try j.objectField("cli");
        try j.write(command_lines.items);
        try j.objectField("slash");
        try j.beginArray();
        for (slash.items) |row| try j.write(row.name.?);
        try j.endArray();
        try j.objectField("slash_excluded");
        try j.write(if (excluded) |e| e.reason else null);
        try j.objectField("docs_line");
        try j.write(if (doc_first > 0) doc_first else null);
        try j.objectField("docs_text");
        try j.write(if (doc_first > 0) doc_text else null);
        try j.objectField("test_files");
        try j.beginArray();
        for (test_files.items) |tf| try j.write(.{ .path = tf.path, .mentions = tf.count });
        try j.endArray();
        try j.objectField("missing");
        try j.write(missing.items);
        try j.endObject();
        return;
    }

    const out = ctx.out;
    const description = tool.description orelse "the person's alone: never an MCP tool (`forbidden_tool_names`)";
    const sentence_end = std.mem.indexOf(u8, description, ". ") orelse description.len;
    try out.print("cap {s}: {s}\n", .{ name, try cli.oneLine(ctx.arena, description[0..@min(sentence_end + 1, description.len)], 140) });
    if (op) |r| {
        try out.print("  op    {s}", .{try refText(ctx, r)});
        if (api) |a| try out.print("  (api {s})", .{try refText(ctx, a)});
        try out.writeByte('\n');
    } else if (api) |a| {
        try out.print("  op    api {s} (no implementation found in {s})\n", .{ try refText(ctx, a), ops_path });
    }
    if (isPersonOnly(tool)) {
        try out.print("  mcp   none by design: {s}:{d}  forbidden_tool_names", .{ tool.path, tool.line });
    } else try out.print("  mcp   {s}:{d}  {s}", .{ tool.path, tool.line, name });
    if (tool.mutates or tool.asks) try out.print(" ({s}{s}{s})", .{ if (tool.mutates) "mutates" else "", if (tool.mutates and tool.asks) ", " else "", if (tool.asks) "asks the person" else "" });
    if (mcp_handler) |r| try out.print("  handler {s}", .{try refText(ctx, r)});
    try out.writeByte('\n');
    const lines_shown = @min(command_lines.items.len, if (ctx.options.all) command_lines.items.len else 3);
    for (command_lines.items[0..lines_shown], 0..) |syntax, i| {
        try out.print("  {s}{s}\n", .{ if (i == 0) "cli   " else "      ", syntax });
    }
    if (command_lines.items.len > lines_shown) try out.print("        … {d} more lines\n", .{command_lines.items.len - lines_shown});
    for (doors[0..@min(doors.len, 2)]) |door| {
        try out.print("  {s}handler {s}\n", .{ if (command_lines.items.len == 0) "cli   " else "      ", try refText(ctx, door.handler) });
    }
    if (slash.items.len > 0) {
        try out.writeAll("  /    ");
        for (slash.items, 0..) |row, i| try out.print("{s} /{s}", .{ if (i == 0) "" else ",", row.name.? });
        try out.print("  {s}:{d}\n", .{ slash_path, slash.items[0].line });
    } else if (excluded) |e| {
        try out.print("  /     excluded: {s}\n", .{try cli.oneLine(ctx.arena, e.reason.?, 140)});
    }
    if (doc_count > 0) {
        try out.print("  docs  {s}:{d}  {s}", .{ commands_doc, doc_first, try cli.oneLine(ctx.arena, doc_text, cli.code_width) });
        if (doc_count > 1) try out.print("  (+{d} line{s} naming it)", .{ doc_count - 1, names.plural(doc_count - 1) });
        try out.writeByte('\n');
    }
    if (test_files.items.len > 0) {
        try out.writeAll("  tests ");
        const tests_shown = @min(test_files.items.len, if (ctx.options.all) test_files.items.len else 4);
        for (test_files.items[0..tests_shown], 0..) |tf, i| try out.print("{s}{s} ({d})", .{ if (i == 0) "" else ", ", tf.path, tf.count });
        if (test_files.items.len > tests_shown) try out.print(", +{d} files", .{test_files.items.len - tests_shown});
        try out.writeByte('\n');
    }
    try out.writeAll("  missing: ");
    if (missing.items.len == 0) try out.writeAll("none");
    for (missing.items, 0..) |m, i| try out.print("{s}{s}", .{ if (i == 0) "" else ", ", m });
    try out.writeByte('\n');
}

const ToolWords = struct {
    tool: []const u8,

    fn score(self: ToolWords, syntax: []const u8) usize {
        var s: usize = 0;
        var parts = std.mem.splitScalar(u8, self.tool, '_');
        while (parts.next()) |part| {
            if (part.len > 1 and hasWord(syntax, part)) s += 1;
        }
        return s;
    }

    fn less(self: ToolWords, a: []const u8, b: []const u8) bool {
        return self.score(a) > self.score(b);
    }
};

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |entry| if (std.mem.eql(u8, entry, item)) return true;
    return false;
}

fn nearest(ctx: cli.Context, tables: Tables, query: []const u8) !void {
    const word = std.mem.trimStart(u8, if (std.mem.startsWith(u8, query, "zigame ")) query["zigame ".len..] else query, "/");
    const Candidate = struct { name: []const u8, distance: usize };
    var candidates: std.ArrayList(Candidate) = .empty;
    const consider = struct {
        fn add(c: cli.Context, list: *std.ArrayList(Candidate), name: []const u8, w: []const u8) !void {
            for (list.items) |e| if (std.mem.eql(u8, e.name, name)) return;
            const d = names.distance(name, w);
            if (d <= @max(2, w.len / 3) or (w.len >= 4 and std.mem.indexOf(u8, name, w) != null)) try list.append(c.arena, .{ .name = name, .distance = d });
        }
    };
    for (tables.tools) |t| try consider.add(ctx, &candidates, t.name.?, word);
    for (tables.slash) |s| if (s.name) |n| try consider.add(ctx, &candidates, try std.fmt.allocPrint(ctx.arena, "/{s}", .{n}), try std.fmt.allocPrint(ctx.arena, "/{s}", .{word}));
    for (tables.usage) |u| if (u.syntax) |s| if (commandWord(s)) |w| try consider.add(ctx, &candidates, try std.fmt.allocPrint(ctx.arena, "zigame {s}", .{w}), try std.fmt.allocPrint(ctx.arena, "zigame {s}", .{word}));
    std.mem.sort(Candidate, candidates.items, {}, struct {
        fn less(_: void, a: Candidate, b: Candidate) bool {
            return a.distance < b.distance or (a.distance == b.distance and a.name.len < b.name.len);
        }
    }.less);
    try ctx.out.print("cap {s}: no tool, command or / row by that name", .{query});
    if (candidates.items.len > 0) {
        try ctx.out.writeAll(". Nearest:");
        for (candidates.items[0..@min(6, candidates.items.len)], 0..) |c, i| try ctx.out.print("{s} {s}", .{ if (i == 0) "" else ",", c.name });
    }
    try ctx.out.writeByte('\n');
}

/// `@"test"` → `test`.
fn identName(slice: []const u8) []const u8 {
    if (std.mem.startsWith(u8, slice, "@\"") and slice.len >= 3) return slice[2 .. slice.len - 1];
    return slice;
}
