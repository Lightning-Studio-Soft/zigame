//! The MCP tool table's rows for lanes: `lane_new`,
//! `lane_ls`, `lane_stop`, `merge_lane`, and Codex's `lane_agent` and
//! `lane_wait` (`session_rows`). `lane_rm` is the person's alone
//! (`forbidden_tool_names`). One run of `api.tools`, which `tool_table.zig`
//! joins in order.
const api = @import("../api.zig");

const Tool = api.Tool;

/// The `lane` argument, said once: in `lane_new`'s description and the
/// server's instructions. Every engine tool's schema carries it as a bare
/// `{"type":"string"}` (`mcp/lane_route.zig`).
pub const lane_argument_sentence = "Every engine tool takes an optional lane argument: without it the call acts on the main copy; with a lane's name it acts on that lane's copy only (its own files, world and checkpoints), answered by the lane's worker process.";

/// This run of the tool table.
pub const rows = [_]Tool{
    .{ .name = "lane_new", .description = "Make a lane: a copy of the project (a git worktree at .claude/worktrees/<name> on branch lane/<name>, made from the last checkpoint, never part of the game) served by its own headless worker, so a subagent can work beside the main copy without touching it. name, or agent_id (a subagent's id; the lane is then agent-<id>) names it: asked again, the lane there is is kept and its worker started again. label says what it is for. " ++ lane_argument_sentence ++ " A lane runs the project's own code only when the main copy is trusted and its code has not changed since the last checkpoint.", .input_schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"},\"agent_id\":{\"type\":\"string\"},\"label\":{\"type\":\"string\"}}}", .mutates = true },
    .{ .name = "lane_ls", .description = "List the lanes: each lane's name, folder, branch, agent id, label, files not in a checkpoint, and its worker (running, stopped, crashed; its last call).", .input_schema = "{\"type\":\"object\",\"properties\":{}}", .mutates = false },
    .{ .name = "lane_stop", .description = "Stop a lane's worker. Its folder and branch stay; lane_new with its name starts it again.", .input_schema = "{\"type\":\"object\",\"required\":[\"name\"],\"properties\":{\"name\":{\"type\":\"string\"}}}", .mutates = true },
    .{ .name = "merge_lane", .description = "Merge a lane back into the main copy as one checkpoint, merge: <lane>: <its last caption>, which Undo takes back; the lane stays. name is the lane. Against the checkpoint the lane began from: what only the lane changed is taken; a scene both changed is merged by entity id (an id both added is renumbered on the lane's side); other text by git's three-way merge; a binary both changed is taken whole. A conflict (both changed the same field, lines or file) changes nothing: the answer lists each (item, entity, field, both values); call again with take lane|main for all, or choices {item: lane|main}. plan: true says what it would do, writes nothing and asks nobody. files, or entities (scenes/main.json#4 or #Name), take only those parts. Only the lane's checkpoints are merged; the main copy's unsaved changes to the same files are saved as a checkpoint first.", .input_schema = "{\"type\":\"object\",\"required\":[\"name\"],\"properties\":{\"name\":{\"type\":\"string\"},\"plan\":{\"type\":\"boolean\"},\"take\":{\"type\":\"string\",\"enum\":[\"lane\",\"main\"]},\"choices\":{\"type\":\"object\",\"additionalProperties\":{\"type\":\"string\",\"enum\":[\"lane\",\"main\"]}},\"files\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"entities\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}}", .mutates = true },
};

/// **Codex's lane sessions**:
/// the main agent's call that starts one, read like Claude Code's `Agent`
/// call (a description and a prompt), and the wait for its end. Both are
/// about the session, never a copy (`lane_route.unroutable`).
pub const session_rows = [_]Tool{
    .{ .name = "lane_agent", .description = "Start a separate Codex session in a new lane (a copy of the project, as lane_new makes) to do a task beside you. description is a few words: its name in the chat and the lane's label. prompt is the whole task, standing alone: the session sees nothing else. name names the lane (else it is named from the description). The session's zigame calls act on its lane only; its approvals come to the person like yours. No time or token limit unless max_minutes or max_tokens sets one (a Turbo run's limits cap both). When it ends its copy gets a checkpoint and zigame tells you how it ended (your next zigame answer, or a turn it starts when you are idle); lane_wait waits for it, merge_lane takes its work. The zigame editor hosting Codex only.", .input_schema = "{\"type\":\"object\",\"required\":[\"description\",\"prompt\"],\"properties\":{\"description\":{\"type\":\"string\"},\"prompt\":{\"type\":\"string\"},\"name\":{\"type\":\"string\"},\"max_minutes\":{\"type\":\"integer\",\"minimum\":1},\"max_tokens\":{\"type\":\"integer\",\"minimum\":1}}}", .mutates = true },
    .{ .name = "lane_wait", .description = "Wait for a lane session lane_agent started to end (name; without it, every one still working), up to wait_seconds (default 300, at most 600), then say how each stands: working, done, or stopped and why, with its last words and the files it changed.", .input_schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"},\"wait_seconds\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":600}}}", .mutates = false },
};
