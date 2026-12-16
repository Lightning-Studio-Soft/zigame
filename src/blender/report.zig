//! **What a Blender job answered** (docs/ASSETS.md → "The art pipeline"): the
//! engine's Python runner prints what a script hands `zigame.result(...)` as
//! one JSON document between two marker lines on stdout, so it is found
//! whatever else Blender printed around it (its own start-up chatter, a
//! script's prints, an exporter's log). `parse` finds the last such pair.
//!
//! The check scripts answer this shape:
//!
//! ```json
//! {"ok": true, "...numbers...": 0, "findings": [{"severity": "warn", "message": "..."}]}
//! ```
//!
//! `Report.findings` reads that list into `api.Diagnostic`s; a report with no
//! `ok` is not ok, and one that is not JSON at all is a finding of its own.
const std = @import("std");
const api = @import("../ops/api.zig");

const Allocator = std.mem.Allocator;

/// The line before the JSON.
pub const result_begin = "ZIGAME_RESULT_BEGIN";
/// The line after it.
pub const result_end = "ZIGAME_RESULT_END";
/// Longest result kept.
pub const max_result_bytes: usize = 4 << 20;

/// The JSON between the LAST marker pair in `stdout`, trimmed; null when
/// there is none (or the end marker never came: the script died mid-answer).
pub fn find(stdout: []const u8) ?[]const u8 {
    const begin = std.mem.lastIndexOf(u8, stdout, result_begin) orelse return null;
    const after_begin = begin + result_begin.len;
    const end_relative = std.mem.indexOf(u8, stdout[after_begin..], result_end) orelse return null;
    const body = std.mem.trim(u8, stdout[after_begin .. after_begin + end_relative], " \t\r\n");
    if (body.len > max_result_bytes) return null;
    return body;
}

/// Whether `text` parses as JSON at all.
pub fn isJson(allocator: Allocator, text: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch return false;
    parsed.deinit();
    return true;
}

/// A check script's report, read.
pub const Report = struct {
    /// The document's `ok`; false when it has none.
    ok: bool,
    /// Its `findings`, as diagnostics on `path` (allocated in `arena`).
    findings: []const api.Diagnostic,
    /// Its `renders` (file names, or paths), as given.
    renders: []const []const u8,
};

/// Read a check's JSON. `path` is what every finding points at. Anything the
/// document does not say is empty; a document that is not an object is a
/// report that is not ok with one finding saying so.
pub fn read(arena: Allocator, json: []const u8, path: []const u8) error{OutOfMemory}!Report {
    var parsed = std.json.parseFromSlice(std.json.Value, arena, json, .{}) catch {
        return .{ .ok = false, .findings = try oneFinding(arena, path, "the check did not answer JSON"), .renders = &.{} };
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |object| object,
        else => return .{ .ok = false, .findings = try oneFinding(arena, path, "the check's answer is not a JSON object"), .renders = &.{} },
    };
    const ok = if (object.get("ok")) |value| value == .bool and value.bool else false;

    var findings: std.ArrayList(api.Diagnostic) = .empty;
    if (object.get("findings")) |value| {
        if (value == .array) {
            for (value.array.items) |item| {
                if (item != .object) continue;
                const message = if (item.object.get("message")) |text| (if (text == .string) text.string else "") else "";
                const severity_text = if (item.object.get("severity")) |text| (if (text == .string) text.string else "warn") else "warn";
                const severity: api.Severity = if (std.mem.eql(u8, severity_text, "err") or std.mem.eql(u8, severity_text, "error"))
                    .err
                else if (std.mem.eql(u8, severity_text, "info"))
                    .info
                else
                    .warn;
                try findings.append(arena, .{ .severity = severity, .message = try arena.dupe(u8, message), .path = try arena.dupe(u8, path) });
            }
        }
    }
    var renders: std.ArrayList([]const u8) = .empty;
    if (object.get("renders")) |value| {
        if (value == .array) {
            for (value.array.items) |item| {
                if (item == .string) try renders.append(arena, try arena.dupe(u8, item.string));
            }
        }
    }
    return .{ .ok = ok, .findings = try findings.toOwnedSlice(arena), .renders = try renders.toOwnedSlice(arena) };
}

fn oneFinding(arena: Allocator, path: []const u8, message: []const u8) error{OutOfMemory}![]const api.Diagnostic {
    const list = try arena.alloc(api.Diagnostic, 1);
    list[0] = .{ .severity = .err, .message = try arena.dupe(u8, message), .path = try arena.dupe(u8, path) };
    return list;
}

/// The last `max` bytes of `text`, cut on a line (the tail of a long output
/// is what says why it failed).
pub fn tail(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    const from = text.len - max;
    const newline = std.mem.indexOfScalarPos(u8, text, from, '\n') orelse return text[from..];
    return text[newline + 1 ..];
}

test {
    _ = @import("report_tests.zig");
}
