//! Fuzz target: a script as `zigame check` reads it (`project/lua_words.zig`,
//! `project/net_script_check.zig`). Any bytes are read to their end, and what is
//! said of them is said of a line that is there.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const lua_words = @import("../../project/lua_words.zig");
const net_script_check = @import("../../project/net_script_check.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// `scripts/*.lua`, read and never run.
pub const target = Target{
    .name = "script_words",
    .format = .text,
    .run = runScript,
    .dictionary = &.{
        "function ",                  "end\n",         "if ",       " then\n",  "else\n", "elseif ", "local ",  "for ",      "while ",                                        " do\n",                "repeat\n",                    "until ",
        "return ",                    "self",          ":set(",     ":destroy", "action", ".data",   ".target", "math.min(", "zigame.net.on_action(\"a\", function(action) ", "zigame.net.is_host()", "zigame.on(\"net_message\", ", "zigame.vars.add(",
        "zigame.world.spawn_prefab(", "zigame.cue(\"", "-- net-ok", "--[[",     "]]",     "[==[",    "]==]",    "on_start",  "on_update",                                     "\\\"",                 "0x1F",                        "..",
        "~=",                         "nil",           "tonumber(",
    },
};

fn runScript(allocator: Allocator, input: []const u8) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const words = try lua_words.read(arena.allocator(), input, net_script_check.mark);
    var line: u32 = 1;
    for (words.list) |word| {
        if (word.line < line) return common.oracle("script_words: a word stands on a line above the one before it", word.text, "");
        line = word.line;
        // Every word is a piece of the file.
        const begins = @intFromPtr(word.text.ptr);
        if (word.text.len > 0 and (begins < @intFromPtr(input.ptr) or begins + word.text.len > @intFromPtr(input.ptr) + input.len)) {
            return common.oracle("script_words: a word is not of the file", word.text, input);
        }
    }
    const last: u32 = @intCast(std.mem.count(u8, input, "\n") + 1);
    const reading = try net_script_check.read(arena.allocator(), input);
    inline for (.{ "changes", "trusts", "written", "cues", "prefabs" }) |list| {
        for (@field(reading, list)) |found| {
            if (found.line < 1 or found.line > last) return common.oracle("script_words: something is said of a line that is not there", list, input);
        }
    }
}
