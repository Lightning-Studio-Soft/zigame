//! **How deep a JSON text nests, without parsing it** (the
//! 2026-09-26 pass).
//!
//! `std.json` parses any depth — iteratively — but everything that walks the
//! resulting `Value` does not: `std.json.Stringify` keeps a fixed 256-level
//! nesting stack under safety checks (level 257 is an index-out-of-bounds
//! panic) and recurses in every mode, so re-serializing a stranger's 300-deep
//! array (an MCP argument, a line of an agent's stream, a `project.json`)
//! crashed the process that read it. Refuse such a text at the door instead:
//! `exceeds` counts `[` and `{` outside strings in one pass over the bytes.
const std = @import("std");

/// The depth the engine's own JSON never comes near (a scene is five deep,
/// an MCP request eight) and every walker handles.
pub const max_depth: usize = 64;

/// Whether `bytes` opens more than `limit` arrays and objects inside each
/// other. Not a validator: text that is not JSON answers whatever its brackets
/// say, and the parser refuses it afterwards.
pub fn exceeds(bytes: []const u8, limit: usize) bool {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (bytes) |byte| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') {
                in_string = false;
            }
            continue;
        }
        switch (byte) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > limit) return true;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return false;
}

/// `text` as a free-form value that whatever walks or writes one can take: `error.NestedTooDeep`
/// past `max_depth`, before a byte of it is parsed. Everything it answers is `arena`'s.
pub fn parseLeaky(arena: std.mem.Allocator, text: []const u8, options: std.json.ParseOptions) (std.json.ParseError(std.json.Scanner) || error{NestedTooDeep})!std.json.Value {
    if (exceeds(text, max_depth)) return error.NestedTooDeep;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, options);
}

test {
    _ = @import("json_depth_tests.zig");
}
