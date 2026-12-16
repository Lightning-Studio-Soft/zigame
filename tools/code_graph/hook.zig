//! `zigame-graph hook`: read a PostToolUse event of the agent's shell and,
//! when `tools/graph` answers what a `sed`, `grep` or `cat` of our code was
//! after, print one line that names the command. Once for each kind of lookup
//! and agent, from the words of the command alone: no index, no file of the
//! project is read. hook.sh runs it; docs/TESTING.md says how to turn it on.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Kind = enum { show, outline, refs, library };
pub const Hint = struct { kind: Kind, text: []const u8 };

const Event = struct {
    session_id: []const u8 = "",
    agent_id: []const u8 = "",
    tool_name: []const u8 = "",
    tool_input: struct {
        command: []const u8 = "",
        pattern: []const u8 = "",
        path: []const u8 = "",
        glob: []const u8 = "",
        file_path: []const u8 = "",
        offset: ?u32 = null,
        limit: ?u32 = null,
    } = .{},
};

/// `event` is the JSON the agent's CLI writes to a hook; `seen` is where a
/// kind already hinted is remembered, or null to always hint.
pub fn run(arena: Allocator, io: Io, event_text: []const u8, seen: ?Io.Dir, out: *Io.Writer) !void {
    const event = std.json.parseFromSliceLeaky(Event, arena, event_text, .{ .ignore_unknown_fields = true }) catch return;
    const found = try hintFor(arena, event) orelse return;
    if (seen) |dir| {
        const who = if (event.agent_id.len > 0) event.agent_id else event.session_id;
        const mark = try std.fmt.allocPrint(arena, "{x:0>16}-{s}", .{ std.hash.Wyhash.hash(0, who), @tagName(found.kind) });
        const file = dir.createFile(io, mark, .{ .exclusive = true }) catch return;
        file.close(io);
    }
    var json: std.json.Stringify = .{ .writer = out };
    try json.write(.{ .hookSpecificOutput = .{ .hookEventName = "PostToolUse", .additionalContext = found.text } });
    try out.writeByte('\n');
}

fn hintFor(arena: Allocator, event: Event) !?Hint {
    const input = event.tool_input;
    if (std.mem.eql(u8, event.tool_name, "Bash")) return hint(arena, input.command);
    if (std.mem.eql(u8, event.tool_name, "Read")) {
        // Whole files and long ranges are read to be worked on.
        if (!isZig(input.file_path) or (input.limit orelse 2000) > 250) return null;
        return try reading(arena, input.file_path, input.offset);
    }
    if (std.mem.eql(u8, event.tool_name, "Grep")) {
        if (input.glob.len > 0 and std.mem.indexOf(u8, input.glob, "zig") == null) return null;
        return try searching(arena, input.pattern, &.{input.path}, false);
    }
    return null;
}

/// The line for a shell command, or null when `tools/graph` has nothing
/// better: the first of its parts that has one.
pub fn hint(arena: Allocator, command: []const u8) !?Hint {
    if (std.mem.indexOf(u8, command, "tools/graph") != null) return null;
    var parts: Parts = .{ .text = command };
    while (try parts.next(arena)) |part| {
        const argv = part.argv;
        // `zig build … | grep error`: a filter of other output.
        if (argv.len < 2 or part.piped) continue;
        const program = std.fs.path.basenamePosix(argv[0]);
        if (is(program, &.{ "grep", "egrep", "rg" })) {
            var pattern: ?[]const u8 = null;
            var around = false;
            var paths: std.ArrayList([]const u8) = .empty;
            var other_files = false;
            var i: usize = 1;
            while (i < argv.len) : (i += 1) {
                const arg = argv[i];
                if (arg.len > 1 and arg[0] == '-') {
                    if (std.mem.startsWith(u8, arg, "-A") or std.mem.startsWith(u8, arg, "-C")) around = true;
                    if (std.mem.startsWith(u8, arg, "--include") and std.mem.indexOf(u8, arg, "zig") == null) other_files = true;
                    if (is(arg, &.{ "-e", "-A", "-B", "-C", "-m", "-g", "-t" })) {
                        i += 1;
                        if (arg[1] == 'e' and i < argv.len) pattern = argv[i];
                        if ((arg[1] == 'g' or arg[1] == 't') and i < argv.len and std.mem.indexOf(u8, argv[i], "zig") == null) other_files = true;
                    }
                } else if (pattern == null) pattern = arg else try paths.append(arena, arg);
            }
            if (other_files) continue;
            if (try searching(arena, pattern orelse continue, paths.items, around)) |found| return found;
        } else if (is(program, &.{ "sed", "cat", "head", "tail" })) {
            var line: ?u32 = null;
            for (argv[1..]) |arg| {
                if (std.mem.eql(u8, arg, "-i")) break;
                if (isZig(arg)) return try reading(arena, arg, line);
                // `120,180p`
                const digits = std.mem.indexOfNone(u8, arg, "0123456789") orelse continue;
                if (digits > 0 and arg[digits] == ',') line = std.fmt.parseInt(u32, arg[0..digits], 10) catch null;
            }
        }
    }
    return null;
}

fn reading(arena: Allocator, path: []const u8, line: ?u32) !Hint {
    if (try library(arena, "", &.{path})) |found| return found;
    const n = line orelse return .{ .kind = .outline, .text = try std.fmt.allocPrint(arena, "tools/graph outline {s} lists what it declares, with lines, in about 60 lines; tools/graph show <name> prints one fn or type.", .{path}) };
    return .{ .kind = .show, .text = try std.fmt.allocPrint(arena, "tools/graph show {s}:{d} prints the whole declaration there with its doc comment; tools/graph show <name> <name> needs no line numbers.", .{ path, n }) };
}

fn searching(arena: Allocator, pattern: []const u8, paths: []const []const u8, around: bool) !?Hint {
    var ours = paths.len == 0;
    var one_file: ?[]const u8 = null;
    for (paths) |path| {
        if (isZig(path)) one_file = path;
        const name = std.fs.path.basename(std.mem.trimEnd(u8, path, "/"));
        if (isZig(path) or name.len == 0 or std.mem.indexOfScalar(u8, name, '.') == null) ours = true;
    }
    if (!ours) return null;
    const names = try searched(arena, pattern);
    if (try library(arena, if (names.len > 0) names[0] else "", paths)) |found| return found;
    // `^pub fn\|^const`: what the file declares.
    if (names.len == 0) {
        const outlines = for ([_][]const u8{ "pub fn", "^fn", "^pub", "^const", "^test", "^    pub" }) |word| {
            if (std.mem.indexOf(u8, pattern, word) != null) break true;
        } else false;
        if (!outlines) return null;
        return .{ .kind = .outline, .text = try std.fmt.allocPrint(arena, "tools/graph outline {s} lists every declaration with its lines, signature and doc line, in about 60 lines.", .{one_file orelse "<file>"}) };
    }
    const joined = try std.mem.join(arena, " ", names);
    if (around or std.mem.indexOf(u8, pattern, "fn ") != null or std.mem.indexOf(u8, pattern, "const ") != null) {
        return .{ .kind = .show, .text = try std.fmt.allocPrint(arena, "tools/graph show {s} prints the source with its doc comment and lines.", .{joined}) };
    }
    return .{ .kind = .refs, .text = try std.fmt.allocPrint(arena, "tools/graph refs {s} lists every mention with its fn and code, and says when the list is complete; callers <fn> goes by type.", .{joined}) };
}

/// The names a pattern looks for: `fn advance(` is `advance`, `a\|b` is both.
/// None when any part is no plain name.
fn searched(arena: Allocator, pattern: []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    const plain = try std.mem.replaceOwned(u8, arena, pattern, "\\|", "|");
    var parts = std.mem.splitScalar(u8, plain, '|');
    while (parts.next()) |part| {
        var name = std.mem.trim(u8, part, "^$() \\.=:{\"");
        for ([_][]const u8{ "\\b", "pub ", "fn ", "const ", "var " }) |word| {
            if (std.mem.startsWith(u8, name, word)) name = name[word.len..];
            if (std.mem.endsWith(u8, name, "\\b")) name = name[0 .. name.len - 2];
        }
        const text = try std.mem.replaceOwned(u8, arena, name, "\\.", ".");
        if (text.len < 3 or is(text, &.{ "pub", "const", "test", "pub fn", "TODO", "error" })) return &.{};
        for (text, 0..) |c, i| {
            const fits = std.ascii.isAlphabetic(c) or c == '_' or (i > 0 and (std.ascii.isDigit(c) or c == '.'));
            if (!fits) return &.{};
        }
        if (names.items.len < 3) try names.append(arena, text);
    }
    return names.items;
}

/// A path in a package or the pinned std: the library's name in the query.
fn library(arena: Allocator, name: []const u8, paths: []const []const u8) !?Hint {
    for (paths) |path| {
        const called = if (std.mem.indexOf(u8, path, "zig-pkg/")) |at| blk: {
            const folder = path[at + "zig-pkg/".len ..];
            const end = std.mem.indexOfAny(u8, folder, "-/*") orelse folder.len;
            // `N-V-…` is a package without a name.
            break :blk if (end > 1) folder[0..end] else "dvui";
        } else if (std.mem.indexOf(u8, path, "lib/std") != null) "std" else continue;
        return .{ .kind = .library, .text = try std.fmt.allocPrint(arena, "tools/graph show {s}.{s} reads the libraries (dvui, ds, sdl3, wgpu, box2d, std) at the version the build pins; zig-pkg/ holds older copies too.", .{ called, if (name.len > 0) name[if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| dot + 1 else 0..] else "<name>" }) };
    }
    return null;
}

fn isZig(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".zig");
}

fn is(text: []const u8, list: []const []const u8) bool {
    for (list) |one| if (std.mem.eql(u8, text, one)) return true;
    return false;
}

/// A shell command's simple commands, with quotes taken off.
const Parts = struct {
    text: []const u8,
    at: usize = 0,
    piped: bool = false,

    const Part = struct { argv: []const []const u8, piped: bool };

    fn next(parts: *Parts, arena: Allocator) !?Part {
        if (parts.at >= parts.text.len) return null;
        var argv: std.ArrayList([]const u8) = .empty;
        var word: std.ArrayList(u8) = .empty;
        var in_word = false;
        const piped = parts.piped;
        parts.piped = false;
        while (parts.at < parts.text.len) {
            const c = parts.text[parts.at];
            parts.at += 1;
            switch (c) {
                '\'', '"' => {
                    in_word = true;
                    while (parts.at < parts.text.len and parts.text[parts.at] != c) : (parts.at += 1) try word.append(arena, parts.text[parts.at]);
                    parts.at += 1;
                },
                ' ', '\t' => if (in_word) {
                    try argv.append(arena, try word.toOwnedSlice(arena));
                    in_word = false;
                },
                ';', '\n', '&', '|' => {
                    parts.piped = c == '|' and (parts.at >= parts.text.len or parts.text[parts.at] != '|');
                    while (parts.at < parts.text.len and (parts.text[parts.at] == '&' or parts.text[parts.at] == '|')) parts.at += 1;
                    break;
                },
                '\\' => if (parts.at < parts.text.len) {
                    in_word = true;
                    try word.appendSlice(arena, parts.text[parts.at - 1 .. parts.at + 1]);
                    parts.at += 1;
                },
                else => {
                    in_word = true;
                    try word.append(arena, c);
                },
            }
        }
        if (in_word) try argv.append(arena, try word.toOwnedSlice(arena));
        return .{ .argv = argv.items, .piped = piped };
    }
};

test "graph hook: each habit gets the query that replaces it, anything else nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { []const u8, ?Kind, []const u8 }{
        .{ "sed -n '120,180p' src/ops/ops.zig", .show, "tools/graph show src/ops/ops.zig:120 " },
        .{ "cd /x && sed -n 120,180p src/ops/ops.zig | head -40", .show, "show src/ops/ops.zig:120 " },
        .{ "cat src/gpu/buffer.zig", .outline, "outline src/gpu/buffer.zig " },
        .{ "grep -n \"^pub fn\\|^fn\\|^pub const\\|^test\" src/gpu/buffer.zig", .outline, "outline src/gpu/buffer.zig " },
        .{ "grep -rn 'advance(' src --include='*.zig' | head", .refs, "refs advance " },
        .{ "grep -rn \"opSetTheme\\|setTheme\" src", .refs, "refs opSetTheme setTheme " },
        .{ "rg -n 'session\\.advance' src/runtime", .refs, "refs session.advance " },
        .{ "grep -n -A 30 \"pub fn advance\" src/ops/tick_ops.zig", .show, "show advance " },
        .{ "grep -rn \"pub fn tooltip\" zig-pkg/dvui_ds-0.1.0-6o/src", .library, "show dvui_ds.tooltip " },
        .{ "sed -n '1,50p' /home/a/.zig/zig-x/lib/std/Io/Dir.zig", .library, "show std.<name> " },
        .{ "grep -rn openFile $(dirname $ZIG)/lib/std/Io", .library, "show std.openFile " },
        // Not our code, not a name, not a lookup, or already the tool.
        .{ "grep -n advance docs/TESTING.md", null, "" },
        .{ "grep -rn advance docs --include='*.md'", null, "" },
        .{ "tools/zig build test > log 2>&1; grep -n 'error:' log.txt", null, "" },
        .{ "tools/zig build test 2>&1 | grep advance", null, "" },
        .{ "grep -rn 'a.*b[0-9]' src", null, "" },
        .{ "sed -i 's/a/b/' src/a.zig", null, "" },
        .{ "tools/graph show advance; sed -n 1,20p src/a.zig", null, "" },
        .{ "git status --short", null, "" },
        .{ "sed -n '", null, "" },
    };
    for (cases) |case| {
        const found = try hint(arena.allocator(), case[0]);
        errdefer std.debug.print("\n{s}\n-> {s}\n", .{ case[0], if (found) |f| f.text else "nothing" });
        try std.testing.expectEqual(case[1], if (found) |f| f.kind else null);
        if (found) |f| try std.testing.expect(std.mem.indexOf(u8, f.text, case[2]) != null);
    }
}

test "graph hook: one line of JSON, once a kind for each agent; a broken event is nothing" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ask = struct {
        fn f(a: Allocator, dir: Io.Dir, event: []const u8) ![]const u8 {
            var out: Io.Writer.Allocating = .init(a);
            try run(a, std.testing.io, event, dir, &out.writer);
            return out.written();
        }
    }.f;
    _ = io;
    const a = arena.allocator();
    const sed = "{\"session_id\":\"s1\",\"hook_event_name\":\"PostToolUse\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"sed -n 5,9p src/a.zig\"},\"tool_response\":{\"stdout\":\"x\"}}";
    try std.testing.expectEqualStrings(
        "{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"additionalContext\":\"tools/graph show src/a.zig:5 prints the whole declaration there with its doc comment; tools/graph show <name> <name> needs no line numbers.\"}}\n",
        try ask(a, tmp.dir, sed),
    );
    try std.testing.expectEqualStrings("", try ask(a, tmp.dir, sed));
    // Another agent of the session has not been told.
    const other = try std.mem.replaceOwned(u8, a, sed, "\"session_id\":\"s1\"", "\"session_id\":\"s1\",\"agent_id\":\"../a2\"");
    try std.testing.expect((try ask(a, tmp.dir, other)).len > 0);
    const read = "{\"session_id\":\"s1\",\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"/r/src/a.zig\"}}";
    try std.testing.expectEqualStrings("", try ask(a, tmp.dir, read));
    const grep = "{\"session_id\":\"s1\",\"tool_name\":\"Grep\",\"tool_input\":{\"pattern\":\"opSetTheme\",\"path\":\"src\"}}";
    try std.testing.expect(std.mem.indexOf(u8, try ask(a, tmp.dir, grep), "tools/graph refs opSetTheme ") != null);
    for ([_][]const u8{ "", "{", "[]", "{\"tool_name\":7}", "{\"tool_name\":\"Bash\",\"tool_input\":null}" }) |broken| {
        try std.testing.expectEqualStrings("", try ask(a, tmp.dir, broken));
    }
}
