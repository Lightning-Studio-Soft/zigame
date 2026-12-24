//! **Old names in what calls zigame** (docs/PROJECT_FORMAT.md -> "When a name
//! changes"): a workflow or a shell script that runs a command by a name an
//! older zigame gave it, and the settings of the agent CLIs, whose rules name
//! tools.
//!
//! - A command says its new name itself when it runs, so `zigame check` only
//!   points at the line: a script is its author's to change.
//! - **A rule says nothing.** It is matched against the names a server offers,
//!   and an old one is not offered: a rule that refused a tool would refuse
//!   nothing after an upgrade. So the upgrade writes today's name into it: in
//!   Claude Code's settings, where a tool is a whole word after `mcp__zigame__`.
//!   The others name one in many places and ways, so there it is listed.
//!
//! A line is heard by the command line's own parser (`cli/args.zig`), which is
//! no search either.
const std = @import("std");
const args = @import("../cli/args.zig");
const old_name = @import("../ecs/old_name.zig");
const old_names = @import("../scene/old_names.zig");
const tool_table = @import("../ops/api/tool_table.zig");
const trust = @import("trust.zig");

const Allocator = std.mem.Allocator;
const Found = old_names.Found;

/// Whether a command, a flag or a tool had another name at all.
pub fn any() bool {
    return args.old_commands.any() or tool_table.anyRenamed();
}

/// Why a command stays as it is.
pub const left_command = "The old name still works, and `zigame upgrade` leaves it: this file is yours to change";
/// Why a rule in the settings that are in no checkpoint does.
pub const left_rule = "The rule does nothing under the old name, and `zigame upgrade` leaves this file, which is in no checkpoint: change it by hand";

/// Why one in the settings of the other agent CLIs does.
pub const left_others_rule = "A rule or a list that has the old name does nothing, and `zigame upgrade` leaves this file: change it by hand";

/// The file a person's own rules are in, which a project does not share.
const own_rules = trust.claude_settings_files[1];

/// Whether the file at `path` is Claude Code's settings for the project.
pub fn isRules(path: []const u8) bool {
    for (trust.claude_settings_files) |file| if (std.mem.eql(u8, path, file)) return true;
    return false;
}

/// Whether the file at `path` is one of the settings of Codex, Gemini CLI or
/// Antigravity CLI.
pub fn isOthersRules(path: []const u8) bool {
    for ([_][]const u8{ ".codex", ".gemini" } ++ trust.antigravity_folders) |folder| {
        if (std.mem.startsWith(u8, path, folder) and path.len > folder.len and path[folder.len] == '/') return true;
    }
    return false;
}

/// Whether the file at `path` is one that runs commands.
pub fn isScript(path: []const u8) bool {
    const name = std.fs.path.basenamePosix(path);
    for ([_][]const u8{ "Makefile", "makefile", "justfile", "Justfile" }) |known| if (std.mem.eql(u8, name, known)) return true;
    for ([_][]const u8{ ".sh", ".bash", ".zsh", ".ps1", ".bat", ".cmd" }) |ending| if (std.ascii.endsWithIgnoreCase(name, ending)) return true;
    const is_yaml = std.mem.endsWith(u8, name, ".yml") or std.mem.endsWith(u8, name, ".yaml");
    return is_yaml and (std.mem.startsWith(u8, path, ".github/") or std.mem.startsWith(u8, path, ".gitlab"));
}

/// Every tool that `bytes`, the settings at `path`, name by an old name.
pub fn inRules(arena: Allocator, path: []const u8, bytes: []const u8) error{OutOfMemory}![]const Found {
    const prefix = "mcp__zigame__";
    var found: std.ArrayList(Found) = .empty;
    var lines: Lines = .{ .bytes = bytes };
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, at, prefix)) |start| {
        const from = start + prefix.len;
        at = from;
        while (at < bytes.len and isWordByte(bytes[at])) at += 1;
        if (start > 0 and isWordByte(bytes[start - 1])) continue;
        const use = oldTool(bytes[from..at]) orelse continue;
        try found.append(arena, .{
            .use = use,
            .line = lines.of(start),
            .start = from,
            .end = at,
            .with = use.now,
            .left = if (std.mem.eql(u8, path, own_rules)) left_rule else "",
        });
    }
    return found.items;
}

/// Every tool that `bytes`, one of the settings `isOthersRules` knows, name by
/// an old name: after one of the prefixes the CLIs give a server's tools, or as
/// a whole string or a part of a table's name in a file that names zigame.
pub fn inOthersRules(arena: Allocator, bytes: []const u8) error{OutOfMemory}![]const Found {
    const names_zigame = std.mem.indexOf(u8, bytes, "zigame") != null;
    var found: std.ArrayList(Found) = .empty;
    var lines: Lines = .{ .bytes = bytes };
    var at: usize = 0;
    while (at < bytes.len) {
        const start = at;
        while (at < bytes.len and isWordByte(bytes[at])) at += 1;
        if (at == start) {
            at += 1;
            continue;
        }
        const from = for ([_][]const u8{ "mcp__zigame__", "mcp_zigame_", "zigame__" }) |prefix| {
            if (std.mem.startsWith(u8, bytes[start..at], prefix)) break start + prefix.len;
        } else bare: {
            if (!names_zigame or start == 0 or at == bytes.len) continue;
            if (std.mem.indexOfScalar(u8, "\"'.", bytes[start - 1]) == null or std.mem.indexOfScalar(u8, "\"'.]", bytes[at]) == null) continue;
            break :bare start;
        };
        const use = oldTool(bytes[from..at]) orelse continue;
        try found.append(arena, .{ .use = use, .line = lines.of(start), .start = from, .end = at, .with = use.now, .left = left_others_rule });
    }
    return found.items;
}

/// What the word `name` says when it is a tool's old name.
fn oldTool(name: []const u8) ?old_name.Use {
    var heard: old_name.Heard = .{};
    const before = old_name.listen(&heard);
    defer _ = old_name.listen(before);
    _ = tool_table.find(name) orelse return null;
    return if (heard.len == 0) null else heard.list[0];
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
}

/// Every command of zigame's that `bytes`, a script, runs by an old name.
pub fn inScript(arena: Allocator, bytes: []const u8) error{OutOfMemory}![]const Found {
    var found: std.ArrayList(Found) = .empty;
    var lines: Lines = .{ .bytes = bytes };
    var shell: Shell = .{ .bytes = bytes };
    while (shell.program()) |start| {
        var given: std.ArrayList([]const u8) = .empty;
        while (given.items.len < 64) try given.append(arena, try shell.argument(arena) orelse break);
        var heard: old_name.Heard = .{};
        const before = old_name.listen(&heard);
        defer _ = old_name.listen(before);
        // A line it refuses (`$GAME`, a flag of another program) was heard as
        // far as it got.
        _ = args.parse(given.items) catch {};
        const line = lines.of(start);
        for (heard.uses()) |use| try found.append(arena, .{ .use = use, .line = line, .start = start, .end = start, .with = "", .left = left_command });
    }
    return found.items;
}

/// `zigame`, however its path is written.
fn isProgram(word: []const u8) bool {
    const slash = if (std.mem.lastIndexOfAny(u8, word, "/\\")) |index| index + 1 else 0;
    const name = word[slash..];
    return std.mem.eql(u8, name, "zigame") or std.ascii.eqlIgnoreCase(name, "zigame.exe");
}

/// The line of one offset after another, from 1.
const Lines = struct {
    bytes: []const u8,
    line: usize = 1,
    counted: usize = 0,

    fn of(self: *Lines, offset: usize) usize {
        self.line += std.mem.count(u8, self.bytes[self.counted..offset], "\n");
        self.counted = offset;
        return self.line;
    }
};

/// A shell's text, near enough for every shell a project has: quotes hold a
/// word together, `\` carries a line on, `#` starts a comment, and `;`, `|`,
/// `&` and brackets end a command.
const Shell = struct {
    bytes: []const u8,
    at: usize = 0,
    /// The quote the whole command stands in (`run: "zigame check ."`).
    inside: ?u8 = null,

    /// The start of the next place that runs zigame; its arguments come next.
    fn program(self: *Shell) ?usize {
        const bytes = self.bytes;
        while (self.at < bytes.len) {
            const start = self.at;
            while (self.at < bytes.len and !isBlank(bytes[self.at]) and !isEnd(bytes[self.at]) and !isQuote(bytes[self.at])) self.at += 1;
            if (self.at == start) {
                self.at += 1;
                continue;
            }
            if (bytes[start] == '#') {
                self.skipLine();
                continue;
            }
            if (!isProgram(bytes[start..self.at])) continue;
            self.inside = null;
            if (self.at < bytes.len and isQuote(bytes[self.at])) {
                self.at += 1;
            } else if (start > 0 and isQuote(bytes[start - 1])) self.inside = bytes[start - 1];
            return start;
        }
        return null;
    }

    /// The next word of the same command, without its quotes; null at its end.
    fn argument(self: *Shell, arena: Allocator) error{OutOfMemory}!?[]const u8 {
        const bytes = self.bytes;
        while (self.at < bytes.len) {
            if (isBlank(bytes[self.at])) self.at += 1 else self.at += self.carriesOn() orelse break;
        }
        if (self.atEnd()) return null;
        if (bytes[self.at] == '#') {
            self.skipLine();
            return null;
        }
        var word: std.ArrayList(u8) = .empty;
        var quote: ?u8 = null;
        while (self.at < bytes.len) : (self.at += 1) {
            const byte = bytes[self.at];
            if (quote) |open| {
                if (byte == '\n') break;
                if (byte == open) quote = null else try word.append(arena, byte);
                continue;
            }
            if (isBlank(byte) or self.atEnd() or self.carriesOn() != null) break;
            if (isQuote(byte)) quote = byte else try word.append(arena, byte);
        }
        return word.items;
    }

    fn atEnd(self: *const Shell) bool {
        return self.at == self.bytes.len or isEnd(self.bytes[self.at]) or self.bytes[self.at] == self.inside;
    }

    fn skipLine(self: *Shell) void {
        self.at = std.mem.indexOfScalarPos(u8, self.bytes, self.at, '\n') orelse self.bytes.len;
    }

    /// The length of the line break that stands here and ends no command.
    fn carriesOn(self: *const Shell) ?usize {
        for ([_][]const u8{ "\\\n", "\\\r\n", "^\r\n", "`\r\n" }) |sign| if (std.mem.startsWith(u8, self.bytes[self.at..], sign)) return sign.len;
        return null;
    }

    fn isBlank(byte: u8) bool {
        return byte == ' ' or byte == '\t' or byte == '\r';
    }

    fn isQuote(byte: u8) bool {
        return byte == '"' or byte == '\'';
    }

    fn isEnd(byte: u8) bool {
        return std.mem.indexOfScalar(u8, ";|&()<>`\n", byte) != null;
    }
};

test {
    _ = @import("old_calls_tests.zig");
}
