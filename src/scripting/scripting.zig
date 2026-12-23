//! zigame scripting — Lua 5.4 for behaviour.
//!
//! The host creates one `ScriptRuntime` per `World`, fills `runtime.input` as
//! the frame's input events arrive, calls `runtime.update(dt)` once per tick and
//! drains `runtime.takeErrors()` for the editor. Everything a script can reach
//! is generated from the Component Registry (`bindings.zig`), so a new built-in
//! component is scriptable without a line of code here.
//!
//! The Lua-side API is documented for humans and agents in `docs/SCRIPTING.md`.
const std = @import("std");

pub const runtime = @import("runtime.zig");
pub const bindings = @import("bindings.zig");
/// The scripts' state as bytes and back, for a rollback (docs/NETWORKING.md).
pub const snapshot = @import("snapshot.zig");
/// Predicted actions in Lua: `zigame.net.act` and `on_action`.
pub const action_calls = @import("action_calls.zig");
pub const cue_calls = @import("cue_calls.zig");
pub const errors = @import("errors.zig");
pub const input = @import("input.zig");
pub const limits = @import("limits.zig");
/// The console's Lua: one line against the live world (docs/SCRIPTING.md →
/// "The console").
pub const console = @import("console.zig");
/// Project tools: `tools/*.lua` registering doors for the agent (docs/PROJECT_FORMAT.md → "Project tools").
pub const project_tools = @import("project_tools.zig");
/// A project tool's argument schema: checked, rendered, applied.
pub const tool_schema = @import("tool_schema.zig");
/// JSON into Lua and Lua into JSON (a tool's arguments and its answer).
pub const lua_json = @import("lua_json.zig");
/// The agent's Lua: a chunk with the scripts' API, answering JSON (D24 as
/// amended, docs/SCRIPTING.md → "The agent's Lua").
pub const run_lua = @import("run_lua.zig");
/// A component's rows from a Lua table (docs/SCRIPTING.md → "Rows").
pub const row_tables = @import("row_tables.zig");
/// Which calls that change the game a chunk made (`ops/lua_take_back.zig`).
pub const writing_calls = @import("writing_calls.zig");
/// A registry that knows every script's declared fields, for a caller with no
/// Session (`zigame build`'s check, a test loading a scene on its own).
pub const fields_registry = @import("fields_registry.zig");

pub const ScriptRuntime = runtime.ScriptRuntime;
pub const Options = runtime.Options;
pub const Instance = runtime.Instance;
pub const ScriptError = errors.ScriptError;
pub const Phase = errors.Phase;
pub const InputSnapshot = input.InputSnapshot;
pub const MemoryLimiter = limits.MemoryLimiter;
pub const WritingCalls = writing_calls.WritingCalls;

/// The Lua binding package this layer is built on (Lua 5.4).
pub const zlua = @import("zlua");

test {
    std.testing.refAllDecls(@This());
    _ = @import("runtime_tests.zig");
    _ = @import("bindings_tests.zig");
    _ = @import("sandbox_tests.zig");
    _ = @import("lost_memory_tests.zig");
    _ = @import("input_tests.zig");
    _ = @import("player_input_tests.zig");
    _ = @import("player_bindings.zig");
    _ = @import("snapshot.zig");
    _ = @import("action_calls.zig");
    _ = @import("cue_calls.zig");
    _ = @import("behaviour_bindings_tests.zig");
    _ = @import("script_fields_tests.zig");
    // A name of the API that changed goes on working.
    _ = @import("old_lua.zig");
    // The console's Lua: the watch language, read-only and write modes.
    _ = @import("console_tests.zig");
    // Project tools: loading, the schema subset, the JSON conversions.
    _ = @import("project_tools_tests.zig");
    _ = @import("tool_schema_tests.zig");
    _ = @import("lua_json_tests.zig");
    _ = @import("fields_registry_tests.zig");
    _ = @import("row_tables.zig");
    // The old names a script says, found without running it.
    _ = @import("lua_old_names.zig");
    // The agent's Lua (D24 as amended): the writing door's sandbox and budget.
    _ = @import("run_lua_tests.zig");
    // The pre-release review's Lua findings.
    _ = @import("review_lua_tests.zig");
    // The cheap ways to move things: one-read set, Transform shortcuts, batches.
    _ = @import("fast_bindings_tests.zig");
    // Lua's small blocks come from a pool, not the host.
    _ = @import("block_pool.zig");
    // zigame's Lua patch: linked in, and counting as stock Lua 5.4.8 does.
    _ = @import("lua_patch_tests.zig");
    // The line a script's time goes to, and what the scripts keep.
    _ = @import("line_finder_tests.zig");
    _ = @import("heap_walk_tests.zig");
}
