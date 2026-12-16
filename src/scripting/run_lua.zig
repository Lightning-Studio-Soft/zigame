//! **The agent's Lua** (docs/SCRIPTING.md → "The agent's Lua", the rule
//! as a person amended it on 2026-09-27): a chunk of Lua run in the game's own
//! sandboxed state, with the scripts' own API, answering what it returned as
//! JSON. The ops layer (`ops/run_lua_ops.zig`) is what reads the world before
//! and after it and decides what the change becomes; this file only runs it.
//!
//! **The environment is a script's**, made fresh for every chunk: `zigame`
//! (the world, its entities' `:get`/`:set`/`:add`/`:remove`, `vars`, physics,
//! audio, ui, save, scene), the safe base library and the five libraries — and
//! nothing a script does not have: no `io`, `os`, `package`, `debug`, `load`,
//! `require` or `dofile`. Two differences, both about what a chunk may NOT
//! leave behind:
//!
//! - **The shared libraries are read-only here.** A script's `string` is the
//!   same table every script uses; a chunk that ran `string.format = nil` in
//!   the live state would break the game for everyone until the next reload.
//!   Here `string`, `table`, `math`, `utf8` and `coroutine` are proxies that
//!   read through and refuse a write.
//! - **Its globals die with it.** Each chunk gets a new environment table, so
//!   two calls never see each other's globals (and none reaches a script).
//!
//! **The budget is the scripts'**: the instruction hook (`resetBudget`) with
//! its over-budget-stays-over rule, so `while true do pcall(f) end` is stopped
//! as surely as `while true do end`; `string.rep` and `table.move` bounded
//! (`limits.bounded_libraries`); the memory cap, strict for the whole call. It
//! runs with no current instance, so `zigame.after`, `every`, `on` and `spawn`
//! refuse (a chunk owns no timers), and with `read_only` off: this is the
//! writing door, and `eval` stays the read-only one.
//!
//! A chunk is tried as an expression first (`return <code>`) and as
//! statements second, the way the console does, so `zigame.vars.get("coins")`
//! answers the number without a `return`.
const std = @import("std");
const zlua = @import("zlua");
const runtime_mod = @import("runtime.zig");
const bindings = @import("bindings.zig");
const errors_mod = @import("errors.zig");
const lua_json = @import("lua_json.zig");

const ScriptRuntime = runtime_mod.ScriptRuntime;
const Allocator = std.mem.Allocator;

/// Longest chunk compiled (64 KiB — a page of code, not a program).
pub const max_source: usize = 64 * 1024;
/// Largest answer, as JSON. A bigger one is refused with the reason: return
/// what you need (a count, a few fields), not the world.
pub const max_answer_bytes: usize = 256 * 1024;
/// The name errors carry: `run_lua:3: attempt to index a nil value`.
pub const chunk_name = "=run_lua";

/// The registry key the environment maker is kept under, one per Lua state:
/// built on the first chunk, and gone with the state.
const maker_key = "zigame.run_lua.maker";

/// What a chunk produced. Both strings are allocated with the caller's
/// allocator.
pub const Outcome = union(enum) {
    /// What it returned, as JSON: `null` for nothing, the value for one, an
    /// array for several.
    ok: []u8,
    /// Why there is no answer, in words: a syntax or runtime error with its
    /// line (`run_lua:2: …`), the budget, the memory cap, or an answer JSON
    /// cannot spell.
    failed: []u8,
};

/// Run `source` in `runtime`'s state. Never a Lua error for the caller: every
/// problem is an `Outcome.failed`. Only allocation failure is an error.
pub fn run(runtime: *ScriptRuntime, source: []const u8, allocator: Allocator) error{OutOfMemory}!Outcome {
    const trimmed = std.mem.trim(u8, source, " \t\r\n");
    if (trimmed.len == 0) return .{ .ok = try allocator.dupe(u8, "null") };
    if (trimmed.len > max_source) {
        return failed(allocator, "the chunk is {d} bytes; run_lua compiles at most {d} (write a script for anything larger)", .{ trimmed.len, max_source });
    }

    const lua = runtime.lua;
    const top = lua.getTop();
    defer lua.setTop(top);
    lua.pushFunction(zlua.wrap(bindings.messageHandler));
    const handler = top + 1;
    if (!pushMaker(runtime)) return failed(allocator, "the Lua environment for run_lua could not be built (see the log)", .{});
    const maker = top + 2;

    // Expression first, statements second: `zigame.vars.get("coins")` answers
    // the number, `for … end` runs.
    const as_return = try std.fmt.allocPrint(allocator, "return {s}", .{trimmed});
    defer allocator.free(as_return);
    lua.loadBuffer(as_return, chunk_name, .text) catch {
        lua.pop(1);
        lua.loadBuffer(trimmed, chunk_name, .text) catch {
            return failed(allocator, "{s}", .{lua.toString(-1) catch "syntax error"});
        };
    };
    const chunk = top + 3;

    // A fresh environment, installed as the chunk's `_ENV`.
    lua.pushValue(maker);
    runtime.resetBudget(lua);
    lua.protectedCall(.{ .args = 0, .results = 1, .msg_handler = handler }) catch {
        return failed(allocator, "the environment for the chunk could not be made: {s}", .{lua.toString(-1) catch "unknown"});
    };
    _ = lua.setUpvalue(chunk, 1) catch return failed(allocator, "the chunk has no environment to run in", .{});

    const previous_current = runtime.current;
    runtime.current = null;
    defer runtime.current = previous_current;
    const previous_read_only = runtime.read_only;
    runtime.read_only = false;
    defer runtime.read_only = previous_read_only;
    const previous_strict = runtime.limiter.strict;
    defer runtime.limiter.strict = previous_strict;

    lua.pushValue(chunk);
    runtime.resetBudget(lua);
    runtime.limiter.strict = true;
    lua.protectedCall(.{ .args = 0, .results = zlua.mult_return, .msg_handler = handler }) catch {
        runtime.limiter.strict = previous_strict;
        const combined = lua.toString(-1) catch "the chunk failed";
        return failed(allocator, "{s}", .{errors_mod.splitTraceback(combined).message});
    };
    runtime.limiter.strict = previous_strict;

    // Everything above the chunk itself is a result.
    const first = chunk + 1;
    const count = lua.getTop() - chunk;
    return answer(allocator, runtime, first, count);
}

/// The results at `first ..< first + count` as JSON, into a bounded buffer.
fn answer(allocator: Allocator, runtime: *ScriptRuntime, first: i32, count: i32) error{OutOfMemory}!Outcome {
    if (count <= 0) return .{ .ok = try allocator.dupe(u8, "null") };
    const buffer = try allocator.alloc(u8, max_answer_bytes);
    defer allocator.free(buffer);
    var writer: std.Io.Writer = .fixed(buffer);
    var out: std.json.Stringify = .{ .writer = &writer };
    var refusal: lua_json.Refusal = .{};
    writeResults(allocator, runtime, first, count, &out, &refusal) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => return failed(allocator, "the chunk answered with {s}", .{refusal.message()}),
        error.WriteFailed => return failed(allocator, "the answer is larger than {d} KiB: return what you need (a count, a few fields), not everything", .{max_answer_bytes / 1024}),
    };
    return .{ .ok = try allocator.dupe(u8, writer.buffered()) };
}

fn writeResults(allocator: Allocator, runtime: *ScriptRuntime, first: i32, count: i32, out: *std.json.Stringify, refusal: *lua_json.Refusal) lua_json.WriteError!void {
    if (count == 1) return lua_json.write(allocator, runtime.lua, first, out, runtime.entity_meta_ref, refusal);
    try out.beginArray();
    var index: i32 = 0;
    while (index < count) : (index += 1) {
        try lua_json.write(allocator, runtime.lua, first + index, out, runtime.entity_meta_ref, refusal);
    }
    try out.endArray();
}

fn failed(allocator: Allocator, comptime format: []const u8, format_args: anytype) error{OutOfMemory}!Outcome {
    return .{ .failed = try std.fmt.allocPrint(allocator, format, format_args) };
}

/// Push the environment maker, building it on the first call in this state.
/// False (logged) when the prelude failed.
fn pushMaker(runtime: *ScriptRuntime) bool {
    const lua = runtime.lua;
    if (lua.getField(zlua.registry_index, maker_key) == .function) return true;
    lua.pop(1);
    const top = lua.getTop();
    lua.pushFunction(zlua.wrap(bindings.messageHandler));
    const handler = top + 1;
    lua.loadBuffer(prelude, "=run_lua-prelude", .text) catch {
        log.err("run_lua prelude: {s}", .{lua.toString(-1) catch "syntax error"});
        lua.setTop(top);
        return false;
    };
    runtime.pushRef(runtime.base_ref);
    runtime.resetBudget(lua);
    lua.protectedCall(.{ .args = 1, .results = 1, .msg_handler = handler }) catch {
        log.err("run_lua prelude: {s}", .{lua.toString(-1) catch "failed"});
        lua.setTop(top);
        return false;
    };
    // Stack: handler, maker. Keep a copy in the registry; leave one pushed.
    lua.pushValue(-1);
    lua.setField(zlua.registry_index, maker_key);
    lua.remove(handler);
    return true;
}

/// Built in Lua because it is Lua: called once with the scripts' base
/// environment, it answers the function that makes one chunk's environment.
/// Everything in it is a local; it defines no global anywhere.
const prelude =
    \\local base = ...
    \\local setmetatable, error, tostring = base.setmetatable, base.error, base.tostring
    \\local function shared(library, name)
    \\  return setmetatable({}, {
    \\    __index = library,
    \\    __newindex = function(_, key)
    \\      error(name .. " is shared by every script: run_lua may not change " .. name .. "." .. tostring(key), 2)
    \\    end,
    \\    __metatable = false,
    \\  })
    \\end
    \\local libraries = {
    \\  string = shared(base.string, "string"),
    \\  table = shared(base.table, "table"),
    \\  math = shared(base.math, "math"),
    \\  utf8 = shared(base.utf8, "utf8"),
    \\  coroutine = shared(base.coroutine, "coroutine"),
    \\}
    \\local meta = {
    \\  __index = function(_, key)
    \\    local library = libraries[key]
    \\    if library ~= nil then return library end
    \\    return base[key]
    \\  end,
    \\  __metatable = false,
    \\}
    \\return function() return setmetatable({}, meta) end
;

const log = @import("../util/log.zig").scoped(.script);

test {
    _ = @import("run_lua_tests.zig");
}
