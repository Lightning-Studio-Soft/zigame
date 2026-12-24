//! **What one agent program does its own way.** Gemini CLI and Antigravity CLI
//! both speak the Agent Client Protocol over stdin and stdout, so one host runs
//! either (`gemini.GeminiHost`: the process, the turns, the questions, the
//! end). What differs is a table of words, values and functions: Gemini CLI's
//! is at the end of `gemini.zig`, Antigravity CLI's in `antigravity.zig`.
const std = @import("std");
const acp = @import("gemini_acp.zig");
const antigravity_acp = @import("antigravity_acp.zig");
const api = @import("api.zig");
const launch = @import("launch.zig");
const models = @import("models.zig");
const turn_usage = @import("turn_usage.zig");
const GeminiHost = @import("gemini.zig").GeminiHost;

const Allocator = std.mem.Allocator;
const ObjectMap = std.json.ObjectMap;

/// The answers a permission request brought, for a program that names them
/// itself.
pub const Choices = antigravity_acp.Choices;
/// Reads them from the request; one that it does not bring is "".
pub const readChoices = antigravity_acp.readChoices;
/// A setting of an open session besides its mode.
pub const Setting = antigravity_acp.Option;

/// **One of the two programs**: what it is told, how its lines are read and
/// what a person reads of it. A field with a default is what only one of them
/// has, and `GeminiHost` does without it for the other.
pub const Cli = struct {
    provider: api.Provider,
    /// Its name in the log, in the ids of its questions and on its processes.
    label: []const u8,
    /// The version the editor was checked with.
    checked_with: []const u8,
    vtable: api.AgentHost.VTable,
    words: Words,
    usage_fields: turn_usage.UsageFields,
    /// The standing instructions and `AGENTS.md` go in front of the first
    /// prompt of a conversation. False: `sessionLine` brings them.
    guide_in_prompt: bool,
    read_only: ReadOnly,
    /// In front of the words of a read-only turn.
    read_only_words: []const u8 = "",
    /// **A refused call ends its whole turn**, and its model hears neither who
    /// refused it nor why. So the host sends the turn on with these words, and
    /// a line for each such call (`GeminiHost.sendOn`). "": it is told, and
    /// goes on by itself.
    refused_words: []const u8 = "",
    /// Work it left running can wake it after a turn is over. No line says
    /// when it is done then, so silence does (`GeminiHost.endQuietTurn`).
    starts_own_turns: bool = false,
    /// Each message and thought has an id, which its pieces share.
    numbered_messages: bool = false,
    /// What it prints on stdout, instead of a message, when it waits for a
    /// sign-in only a terminal can give.
    sign_in_lines: []const []const u8 = &.{},

    /// Its command line and environment, or why it is not started.
    prepare: *const fn (host: *GeminiHost, arena: Allocator, config: api.SpawnConfig) api.Error!Start,
    /// Opens a session, or goes on with `resume_id`. One line, in `arena`.
    sessionLine: *const fn (host: *GeminiHost, arena: Allocator, rpc_id: i64, resume_id: ?[]const u8) Allocator.Error![]const u8,
    /// What the answer to `sessionLine` offers.
    readSession: *const fn (allocator: Allocator, result: ObjectMap) Allocator.Error!Offer,
    /// A tool call as the rest of the engine reads one; null for what gets no card.
    readCall: *const fn (host: *const GeminiHost, arena: Allocator, tool_call: ObjectMap) Allocator.Error!?acp.Call,
    /// What a finished call said.
    resultText: *const fn (arena: Allocator, update: ObjectMap) Allocator.Error![]const u8,
    /// `GeminiHost.decide`.
    decide: *const fn (host: *const GeminiHost, call: acp.Call) GeminiHost.Decision,
    /// The line that answers a permission request.
    replyLine: *const fn (allocator: Allocator, request_id: []const u8, choices: Choices, answer: Answer) Allocator.Error![]u8,
    /// Why the session cannot go on after this line on stderr, or null.
    fatalLine: *const fn (line: []const u8) ?[]const u8,

    // What only a program set up in its open session needs; null: not this one.

    /// Why a version that answered `initialize` like this is too old, or null.
    tooOld: ?*const fn (result: ObjectMap) ?[]const u8 = null,
    /// Sets the model or its level. Null: they are on the command line.
    settingLine: ?*const fn (allocator: Allocator, rpc_id: i64, session_id: []const u8, setting: Setting, value: []const u8) Allocator.Error![]u8 = null,
    /// What a person reads when a setting was refused with the words `said`.
    settingRefused: ?*const fn (arena: Allocator, setting: Setting, value: []const u8, said: []const u8) Allocator.Error![]const u8 = null,
    /// The mode an update says the session is in now, or null when it is no
    /// news of one.
    modeIn: ?*const fn (update: ObjectMap) ?[]const u8 = null,
    /// The steps of its checklist tool, or null for any other call.
    readSteps: ?*const fn (arena: Allocator, tool_call: ObjectMap) Allocator.Error!?[]const api.TodoItem = null,
    /// Whether a message is the program's own word that the turn failed, said
    /// as if by the model, and what a person reads for it.
    isNotice: ?*const fn (text: []const u8) bool = null,
    noticeText: ?*const fn (arena: Allocator, notice: []const u8) Allocator.Error![]const u8 = null,
    /// A call ran and nobody was asked: why the turn stops for it, or null
    /// when it may go on.
    ranUnasked: ?*const fn (host: *const GeminiHost, call: acp.Call) ?[]const u8 = null,

    /// Ends processes of its own that it can leave behind. Called while it
    /// still runs, just before its input closes. Null: it leaves none.
    endHelpers: ?*const fn (io: std.Io, program: *const std.process.Child) void = null,
};

/// How a turn that may change nothing (Explain) is held to that.
pub const ReadOnly = enum {
    /// The program has a mode that only reads: the turn runs in it.
    cli_mode,
    /// It has none: `Cli.decide` refuses everything but reads, and the
    /// engine's own gate what its tools would change.
    host,
};

/// What `Cli.prepare` makes of a session the editor wants.
pub const Start = union(enum) {
    run: struct { argv: []const []const u8, environ: launch.Environ },
    /// It would not be safe, or could not work: the words for the chat.
    refused: []const u8,
};

/// What an open session offers (`models` is the caller's to free).
pub const Offer = struct {
    models: models.ModelList = .{},
    /// The model it runs, "" when it does not say.
    current: []const u8 = "",
};

/// What the host says to a permission request.
pub const Answer = enum {
    /// This once.
    allow,
    refuse,
    /// The person stopped the turn.
    cancel,
};

/// What a person reads.
pub const Words = struct {
    name: []const u8,
    sign_in: []const u8,
    untrusted: []const u8,
    open_timeout: []const u8,
    empty_answer: []const u8,
    /// It ended before it answered at all ("": the chat says its exit code).
    ended_early: []const u8,
    /// It would not go into the mode a read-only turn, or any other, runs in.
    read_only_refused: []const u8,
    mode_refused: []const u8,
    /// It was sent on after a refused call as often as it may be.
    refused_often: []const u8,

    // The sentences both share, with the program's own name in them.
    other_protocol: []const u8,
    nameless_session: []const u8,
    not_opened: []const u8,
    changed_call: []const u8,
    unreadable_call: []const u8,
    step_limit: []const u8,
    length_limit: []const u8,
    stopped_early: []const u8,

    /// The sentences each program has its own of; `of` makes the shared ones.
    pub const Own = struct {
        sign_in: []const u8,
        untrusted: []const u8,
        open_timeout: []const u8,
        empty_answer: []const u8,
        ended_early: []const u8 = "",
        read_only_refused: []const u8 = "",
        mode_refused: []const u8,
        refused_often: []const u8 = "",
    };

    /// The words of the program `name` ("Gemini CLI"), whose answers are
    /// `model`'s ("Gemini") and which the editor was checked with at `version`.
    pub fn of(comptime name: []const u8, comptime model: []const u8, comptime version: []const u8, comptime own: Own) Words {
        return .{
            .name = name,
            .sign_in = own.sign_in,
            .untrusted = own.untrusted,
            .open_timeout = own.open_timeout,
            .empty_answer = own.empty_answer,
            .ended_early = own.ended_early,
            .read_only_refused = own.read_only_refused,
            .mode_refused = own.mode_refused,
            .refused_often = own.refused_often,
            .other_protocol = "This " ++ name ++ " speaks another version of its protocol than the editor. The editor was checked with " ++ name ++ " " ++ version ++ ".",
            .nameless_session = name ++ " opened a session and did not say which.",
            .not_opened = name ++ " could not open a session; the log says why.",
            .changed_call = "the person changed the call, which " ++ name ++ " cannot run; make the call they want instead",
            .unreadable_call = name ++ " did not say what this call would do, so nobody could be asked about it",
            .step_limit = name ++ " stopped at its own limit of steps in one turn.",
            .length_limit = model ++ "'s answer reached its length limit and was cut off.",
            .stopped_early = model ++ " stopped before it finished.",
        };
    }
};
