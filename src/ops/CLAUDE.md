# src/ops/: the ops layer and adding a capability

Moved from AGENTS.md.

## The ops layer and its three doors

Every capability is one function on `ops.Session` (`src/ops/ops.zig`: the type, its fields, open/deinit/pump and the vtable; the ops themselves live in `src/ops/*_ops.zig`, one concept per file, re-declared on `Session`), which owns the
`Project`, the `ComponentRegistry`, the live `World` and the play state; `api.Ops`
(`src/ops/api.zig`) is the vtable the UI, the CLI and the MCP server call. Rules:

- `Session.ops()` is for the owner thread only. Other threads (the MCP server's
  connections) use `Session.threadSafeOps()`: every call is queued in `ops/mailbox.zig` and
  blocks until the owner runs `session.pump()` (once per frame) or `pumpBlocking()` (headless
  hosts). `mailbox.close()` before joining those threads, or a caller waiting on a reply
  deadlocks the join. The MCP server serves its connections side by side and never shares
  its port.
- Results are allocated with the caller's allocator; free them with the `Session.free*`
  helpers or use an arena. Every failure maps to `api.Error` with the detail in the log
  (`logs` op, log drawer). Some ops answer a refusal as a value (`refused`), never an error.
- Git is the undo stack: `checkpoint` commits `agent: <summary>` or `edit: <summary>`, and
  undo reverts only such a commit — a human action, never an MCP tool
  (docs/PROJECT_FORMAT.md → "Checkpoints and undo"). A file-writing op makes ONE `edit:`
  checkpoint.
- **What is the person's stays the person's.** An op that downloads a program, deletes
  their files, publishes, opens a socket, rewrites history or grants a permission is listed
  in `api.forbidden_tool_names` (a test in `api.zig` keeps it out of the tool list); the one
  socket a tool opens is what the game itself asked for in the agent's run, after the
  person's yes (`allow_game_network`, docs/NETWORKING.md). A tool
  whose effect reaches past the project (fetching or running code, money, signing) is marked
  `requires_user_interaction` and asks on the approval card (its Always allow is the
  engine's per-user store, written only by a card's click). A project edit the turn's
  checkpoint keeps never asks: list it in `agent/api.zig` `auto_approved_mutators` and
  `agent/allowlist_tests.zig`. Live session state (the selection, play changes, time controls, the
  debug-draw set) has MCP tools and no CLI door: one process cannot hand it to the next.
- Play snapshots the world, Stop restores it and resets the harness and the physics world;
  while playing, a scene save writes the snapshot, never the running frame, and the agent's
  edits reach the snapshot too (docs/TESTING.md → "Frame numbering, and what Stop resets").
- **Runtime handles live in a side table keyed by entity**: state too big for a component (a
  physics body, a crowd's rows, a planet's chunks) lives on the Session, made with every
  adopted world and reset with it — never in the World's components.

### Adding a capability

One op + one CLI subcommand (`cli/args.zig` line + an `execute` case in `cli/commands.zig` whose handler lives in the
area's `cli/*_commands.zig`) + one row in
`api.tools` (in its run's `src/ops/api/tools_*.zig`, kept in table order — `tool_table_tests.zig` holds it; request and result types in `src/ops/api/<area>.zig`, re-exported from `api.zig`; the MCP server and the CLI help derive from it) + its MCP handler in `mcp/<area>_tools.zig`, named in `callTool`'s switch in `mcp/tools.zig` + a test in `ops_tests.zig` +
its row in `editor/slash_commands.zig` — the chat's `/` door, or a reasoned entry in
`slash_commands.excluded`; `slash_commands_tests.zig` fails for a tool (or a
`forbidden_tool_names` entry) with neither. A `/` command parses its flags with
`args.parseWords` (the CLI's own parser) and runs through `mcp/tools.call` (the agent's
handler); a tool marked `requires_user_interaction` asks on the approval card first, and a
file-writing one makes one `edit:` checkpoint.
 Mark whether the tool mutates: the
default allowlist is derived from `api.tools` (a tool that neither mutates nor needs a person
is approved by construction) and a read-only turn refuses every mutating tool, so an
unmarked writer slips past both; a tool on the allowlist never replaces the live world
(`run_tests` puts back the one it found). Its description reaches every project's agent
guide as written (docs/PROJECT_FORMAT.md → "The agent guide"), and a recipe that names it is
run by `mcp/agent_recipes_tool_tests.zig`. A new tool that edits the scene or the project and
makes no checkpoint of its own joins `CheckpointReminder.edits`;
 a new door that makes an entity for the person
calls `art_style_ops.styleNew` (docs/RENDERING.md → "Art styles"), and `procgen_ops.startNew` on
each component it adds (docs/PROCGEN.md → "Where detail levels meet"); a new command gets its
line in docs/COMMANDS.md, and it or a new flag its version in `cli/new_commands.zig`. What a person can do
with it is a row of `project/features.zig` (what `how_to`, `/help` and docs/FEATURES.md answer from), or a
word in the row it belongs to: `features_tests` and `editor/feature_doors_tests` fail by its name and say which.

