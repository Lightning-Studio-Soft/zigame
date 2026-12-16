//! The Zig compiler's error output, as `api.Diagnostic`s (the rule (4)).
//!
//! The compiler runs at the project root with project-relative paths, so an
//! error in the project's own code reads `src\root.zig:18:23: error: …` and
//! becomes `{ path = "src/root.zig", line = 18, message = "…" }` — exactly what
//! `zigame check` prints as `src/root.zig:18: error: …`. A `note:` becomes an
//! info line under it; a line with no location (`error: unable to load …`) is
//! an error with no path; source excerpts and carets are dropped. When the
//! compiler failed and said nothing this parser recognises, the first line of
//! what it did say is kept, so a failure is never silent.
const std = @import("std");
const api = @import("../ops/api.zig");

const Allocator = std.mem.Allocator;

/// Most diagnostics taken from one build (the compiler can print thousands).
pub const max_diagnostics: usize = 64;

/// Parse `output` (the compiler's stderr). `project_root` makes an absolute
/// path inside the project relative. Every string is allocated with
/// `allocator`; free the slice with `validate.freeDiagnostics`.
pub fn parse(allocator: Allocator, output: []const u8, project_root: []const u8) Allocator.Error![]api.Diagnostic {
    var list: std.ArrayList(api.Diagnostic) = .empty;
    errdefer freeList(allocator, &list);
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw_line| {
        if (list.items.len >= max_diagnostics) break;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const parsed = parseLine(line) orelse continue;
        const message = try allocator.dupe(u8, parsed.message);
        errdefer allocator.free(message);
        const path: ?[]u8 = if (parsed.path) |raw_path| try normalizePath(allocator, raw_path, project_root) else null;
        errdefer if (path) |owned| allocator.free(owned);
        try list.append(allocator, .{ .severity = parsed.severity, .message = message, .path = path, .line = parsed.line });
    }
    return list.toOwnedSlice(allocator);
}

/// `parse`, plus the rule that a failed build always says something: when no
/// line was recognised, the first non-empty line of `output` (or `fallback`)
/// becomes one error.
pub fn parseFailure(allocator: Allocator, output: []const u8, project_root: []const u8, fallback: []const u8) Allocator.Error![]api.Diagnostic {
    const found = try parse(allocator, output, project_root);
    for (found) |diagnostic| {
        if (diagnostic.severity == .err) return found;
    }
    errdefer freeSlice(allocator, found);
    var first: []const u8 = fallback;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len > 0) {
            first = line;
            break;
        }
    }
    const message = try allocator.dupe(u8, first);
    errdefer allocator.free(message);
    const grown = try allocator.alloc(api.Diagnostic, found.len + 1);
    @memcpy(grown[0..found.len], found);
    grown[found.len] = .{ .severity = .err, .message = message };
    allocator.free(found);
    return grown;
}

/// One recognised line.
pub const Line = struct {
    severity: api.Severity,
    path: ?[]const u8,
    line: ?u32,
    message: []const u8,
};

/// Recognise one line of compiler output, or null (an excerpt, a caret, a
/// blank). `path:line:column: error: message`, with or without a Windows
/// drive letter; `error: message` with no location.
pub fn parseLine(line: []const u8) ?Line {
    const kinds = [_]struct { tag: []const u8, severity: api.Severity }{
        .{ .tag = "error: ", .severity = .err },
        .{ .tag = "note: ", .severity = .info },
        .{ .tag = "warning: ", .severity = .warn },
    };
    for (kinds) |kind| {
        if (std.mem.startsWith(u8, line, kind.tag)) {
            return .{ .severity = kind.severity, .path = null, .line = null, .message = line[kind.tag.len..] };
        }
        // `<location>: <tag>` — the location is everything before ": ".
        var search_from: usize = 0;
        while (std.mem.indexOfPos(u8, line, search_from, kind.tag)) |at| : (search_from = at + 1) {
            if (at < 2 or line[at - 2] != ':' or line[at - 1] != ' ') continue;
            const parsed = splitLocation(line[0 .. at - 2]) orelse continue;
            return .{ .severity = kind.severity, .path = parsed.path, .line = parsed.line, .message = line[at + kind.tag.len ..] };
        }
    }
    return null;
}

const Location = struct { path: []const u8, line: u32 };

/// `path:line:column` → path and line. The path may itself hold a colon (a
/// drive letter), so the two numbers are taken from the right.
fn splitLocation(location: []const u8) ?Location {
    const column_colon = std.mem.lastIndexOfScalar(u8, location, ':') orelse return null;
    const column = location[column_colon + 1 ..];
    if (column.len == 0 or !allDigits(column)) return null;
    const before_column = location[0..column_colon];
    const line_colon = std.mem.lastIndexOfScalar(u8, before_column, ':') orelse return null;
    const line_text = before_column[line_colon + 1 ..];
    if (line_text.len == 0 or !allDigits(line_text)) return null;
    const path = before_column[0..line_colon];
    if (path.len == 0) return null;
    const line = std.fmt.parseInt(u32, line_text, 10) catch return null;
    return .{ .path = path, .line = line };
}

fn allDigits(text: []const u8) bool {
    for (text) |char| {
        if (!std.ascii.isDigit(char)) return false;
    }
    return true;
}

/// Forward slashes, no leading `./`, and project-relative when the path is
/// inside `project_root`.
fn normalizePath(allocator: Allocator, raw: []const u8, project_root: []const u8) Allocator.Error![]u8 {
    const path = try allocator.dupe(u8, raw);
    defer allocator.free(path);
    std.mem.replaceScalar(u8, path, '\\', '/');
    const root_copy = try allocator.dupe(u8, project_root);
    defer allocator.free(root_copy);
    std.mem.replaceScalar(u8, root_copy, '\\', '/');
    const root = std.mem.trimEnd(u8, root_copy, "/");
    var relative: []const u8 = path;
    if (root.len > 0 and relative.len > root.len + 1 and startsWithIgnoreCase(relative, root) and relative[root.len] == '/') {
        relative = relative[root.len + 1 ..];
    }
    while (std.mem.startsWith(u8, relative, "./")) relative = relative[2..];
    return allocator.dupe(u8, relative);
}

/// Windows paths compare without case (`D:\Dev` and `d:\dev` are one folder).
fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn freeList(allocator: Allocator, list: *std.ArrayList(api.Diagnostic)) void {
    for (list.items) |diagnostic| freeOne(allocator, diagnostic);
    list.deinit(allocator);
}

fn freeSlice(allocator: Allocator, diagnostics: []api.Diagnostic) void {
    for (diagnostics) |diagnostic| freeOne(allocator, diagnostic);
    allocator.free(diagnostics);
}

fn freeOne(allocator: Allocator, diagnostic: api.Diagnostic) void {
    allocator.free(diagnostic.message);
    if (diagnostic.path) |path| allocator.free(path);
}

/// Free what `parse` or `parseFailure` returned.
pub const free = freeSlice;
