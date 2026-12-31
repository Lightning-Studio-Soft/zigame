//! `@` mentions and `/` commands for the chat composer (docs/ROADMAP.md Phase 3
//! "Context injection … `@` mentions").
//! Two independent features share one completion popup in
//! `chat_pane.zig`:
//!
//!  - `@name` completes to an entity from `listEntities`, or one of the three
//!    special mentions `@scene` / `@screenshot` / `@errors`. Resolved at send
//!    time into one "Context:" section per mention.
//!  - `/command` completes to one of the built-in commands or one of the ops
//!    doors (`slash_commands.zig`: a `/` command for every `api.tools` row),
//!    which the pane runs directly against `ops`/`Session` instead of sending
//!    a turn to the agent — no API cost. A built-in keeps its name.
//!
//! Trigger detection reads the composer's raw text, not the caret: the
//! `ds.chat.composer` widget owns the `TextEntryWidget` internally and does
//! not expose it, so "the token being typed" is defined as the text's LAST
//! whitespace-delimited word (`@` triggers there always; `/` only when that
//! word is also the FIRST — i.e. the composer holds nothing else yet). This
//! matches the common case (typing forward, not editing mid-buffer) and is a
//! known, documented limit rather than an oversight.
const std = @import("std");

/// The platform's primary modifier in a hint: `Cmd` on macOS, `Ctrl` elsewhere.
const mod_name = @import("shortcuts.zig").primary_name;
const ops_api = @import("../ops/api.zig");
const picture_errors = @import("../ops/picture_errors.zig");
const Session = @import("../ops/ops.zig").Session;
const conversation = @import("conversation.zig");
const slash_commands = @import("slash_commands.zig");

const Allocator = std.mem.Allocator;
const Entity = ops_api.Entity;

// ─── Composer trigger detection ─────────────────────────────────────────────

pub const TriggerKind = enum { mention, command };

/// The active `@`/`/` trigger at the end of the composer's text.
pub const Trigger = struct {
    kind: TriggerKind,
    /// Byte offset of the trigger character (`@` or `/`) in the source text.
    start: usize,
    /// Text after the trigger character (a slice of the source; "" right
    /// after typing just `@` or `/`, matching every candidate).
    query: []const u8,
};

/// The trigger at the end of `text`, or null. `@` triggers from the last
/// word wherever it is; `/` only when that word is the first (so "look at
/// /path" does not open the command popup, but a message that is only
/// "/step" or "/step 3" does, from the first keystroke).
pub fn detectTrigger(text: []const u8) ?Trigger {
    const last_space = std.mem.lastIndexOfAny(u8, text, " \t\r\n");
    const word_start = if (last_space) |index| index + 1 else 0;
    const word = text[word_start..];
    if (word.len == 0) return null;
    return switch (word[0]) {
        '@' => .{ .kind = .mention, .start = word_start, .query = word[1..] },
        '/' => if (word_start == 0) .{ .kind = .command, .start = word_start, .query = word[1..] } else null,
        else => null,
    };
}

// ─── Popup candidates ───────────────────────────────────────────────────────

pub const CandidateKind = enum { entity, scene, screenshot, errors, command };

/// One row of the completion popup. Holds no formatted `#id` text — the
/// picker composes `Name#id` at insert/display time (`candidateInsertText`)
/// so this stays a plain value type with no allocation.
pub const Candidate = struct {
    kind: CandidateKind,
    /// Bare name: an entity's name, `scene`/`screenshot`/`errors`, or a
    /// command's name (no leading `@`/`/`, no `#id`).
    name: []const u8,
    /// `.entity` only.
    entity: ?Entity = null,
    /// `.entity` only: another entity in the full list shares `name`, so the
    /// picker must disambiguate with `#id`.
    ambiguous: bool = false,
    /// `.command` only: `/step [n]`.
    usage: []const u8 = "",
    /// `.command` only: one-line description shown next to the name.
    help: []const u8 = "",
};

/// Candidate rows a popup draws at once (also the send-time mention cap,
/// `max_mentions`, so "what you can pick" and "what gets resolved" agree).
pub const max_candidates = 8;

fn prefixMatch(name: []const u8, query: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(name, query);
}

/// The name IS what was typed (case-insensitive). An empty query is nobody's
/// exact name: a bare `/` lists everything in table order.
fn exactMatch(name: []const u8, query: []const u8) bool {
    return query.len > 0 and std.ascii.eqlIgnoreCase(name, query);
}

/// **The passes a candidate list is filled in: exact names first, then every
/// other prefix match**, each in its table's own order. A name that is a
/// prefix of a longer one lost to it otherwise — `screens` sits under
/// `screenshot` in the command table, so `/screens` highlighted `/screenshot`
/// and Enter replaced what had been typed with it (live drive, 2026-09-24).
const match_passes = [_]bool{ true, false };

/// One flag per entity: another entity in the list shares its name, so a pick
/// has to disambiguate with `#id`. Caller frees.
///
/// Computed **once per popup open**, not once per keystroke: `mentionCandidates`
/// used to answer the same question with a nested scan over every entity, for
/// every entity that matched the query — O(n²) every frame the popup was open,
/// on a list that had itself just been rebuilt by `listEntities`.
pub fn duplicateNames(allocator: Allocator, entities: []const ops_api.EntitySummary) Allocator.Error![]bool {
    const flags = try allocator.alloc(bool, entities.len);
    errdefer allocator.free(flags);
    @memset(flags, false);
    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    defer seen.deinit(allocator);
    try seen.ensureTotalCapacity(allocator, @intCast(entities.len));
    for (entities, 0..) |entity, index| {
        const slot = seen.getOrPutAssumeCapacity(entity.name);
        if (slot.found_existing) {
            flags[slot.value_ptr.*] = true;
            flags[index] = true;
        } else {
            slot.value_ptr.* = index;
        }
    }
    return flags;
}

/// `@` completions for `query`, into `out` (returns how many were written,
/// at most `out.len`): the three special mentions first when they match,
/// then every entity in `entities` whose name starts with `query`
/// (case-insensitive) — and ahead of all of them, whatever's name IS the query
/// (`match_passes`). `duplicate` is `duplicateNames(entities)` — same length,
/// same order; pass `&.{}` and nothing is marked ambiguous.
pub fn mentionCandidates(entities: []const ops_api.EntitySummary, duplicate: []const bool, query: []const u8, out: []Candidate) usize {
    var count: usize = 0;
    const specials = [_]struct { kind: CandidateKind, name: []const u8 }{
        .{ .kind = .scene, .name = "scene" },
        .{ .kind = .screenshot, .name = "screenshot" },
        .{ .kind = .errors, .name = "errors" },
    };
    for (match_passes) |exact_pass| {
        for (specials) |special| {
            if (count == out.len) return count;
            if (!prefixMatch(special.name, query)) continue;
            if (exactMatch(special.name, query) != exact_pass) continue;
            out[count] = .{ .kind = special.kind, .name = special.name };
            count += 1;
        }
        for (entities, 0..) |entity, index| {
            if (count == out.len) return count;
            if (!prefixMatch(entity.name, query)) continue;
            if (exactMatch(entity.name, query) != exact_pass) continue;
            out[count] = .{
                .kind = .entity,
                .name = entity.name,
                .entity = entity.id,
                .ambiguous = index < duplicate.len and duplicate[index],
            };
            count += 1;
        }
    }
    return count;
}

/// **How many candidates match, before the popup's cap.** A popup that shows
/// `max_candidates` rows and nothing else says "these are the completions",
/// and for a bare `/` that is a lie: fourteen commands exist and eight are
/// drawn, so `/undo`, `/clear`, `/new` and `/help` simply were not in the
/// product as far as a reader could tell (gate run 2026-09-04). The count is
/// what lets the popup say `6 more — keep typing`.
pub fn mentionMatchCount(entities: []const ops_api.EntitySummary, query: []const u8) usize {
    var total: usize = 0;
    for ([3][]const u8{ "scene", "screenshot", "errors" }) |special| {
        if (prefixMatch(special, query)) total += 1;
    }
    for (entities) |entity| {
        if (prefixMatch(entity.name, query)) total += 1;
    }
    return total;
}

/// The same for `/` commands: the built-ins and every ops door
/// (`slash_commands.commands`) whose name a built-in does not already take.
pub fn commandMatchCount(query: []const u8) usize {
    var total: usize = 0;
    for (commands) |command| {
        if (prefixMatch(command.name, query)) total += 1;
    }
    for (slash_commands.commands) |command| {
        if (isBuiltin(command.name)) continue;
        if (prefixMatch(command.name, query)) total += 1;
    }
    return total;
}

/// Whether a built-in command has this name (it then shows once, as itself).
fn isBuiltin(name: []const u8) bool {
    for (commands) |command| {
        if (std.mem.eql(u8, command.name, name)) return true;
    }
    return false;
}

/// How many matches the popup could not show. Zero means the list is complete,
/// which is the only case where showing no footer is honest.
pub fn hiddenMatches(total: usize, shown: usize) usize {
    return total -| shown;
}

/// The bare text a pick inserts after `@`/`/` (no trigger char, no trailing
/// space): the entity's name, `Name#id` when `ambiguous`, or the bare
/// command/special name. Written into `buffer`, returned as a slice of it
/// (or of `candidate.name` directly when nothing needs formatting).
pub fn candidateInsertText(candidate: Candidate, buffer: []u8) []const u8 {
    if (candidate.kind == .entity and candidate.ambiguous) {
        return std.fmt.bufPrint(buffer, "{s}#{d}", .{ candidate.name, candidate.entity.? }) catch candidate.name;
    }
    return candidate.name;
}

/// True when what has been typed already IS this candidate, exactly.
///
/// `Trigger.query` is what follows the sigil, so `/test` gives "test". Enter on
/// an exact match must RUN the message rather than complete it: picking a
/// candidate that only adds a trailing space made `/test` take two Enters —
/// the first "picked" `/test `, the second sent it (the Phase 7 gate run).
/// Case-insensitive, because the commands are typed in lower case and the
/// popup lists them that way.
pub fn queryIsExact(query: []const u8, candidate: Candidate) bool {
    if (query.len == 0) return false;
    var buffer: [80]u8 = undefined;
    const insert = candidateInsertText(candidate, &buffer);
    return std.ascii.eqlIgnoreCase(query, insert);
}

// ─── `/` commands ────────────────────────────────────────────────────────

pub const Command = struct {
    /// Bare name, e.g. "step" (no leading `/`).
    name: []const u8,
    /// Shown in the popup and `/help`: e.g. "/step [n]".
    usage: []const u8,
    help: []const u8,
};

/// One row per built-in command, in the order `/help` and the popup show
/// them.
pub const commands = [_]Command{
    .{ .name = "play", .usage = "/play", .help = "Start running the scene." },
    .{ .name = "pause", .usage = "/pause", .help = "Pause a running scene." },
    .{ .name = "stop", .usage = "/stop", .help = "Stop and restore the world to before Play." },
    .{ .name = "step", .usage = "/step [n]", .help = "Advance a paused scene by n frames (default 1)." },
    .{ .name = "screenshot", .usage = "/screenshot", .help = "Render the scene to a PNG." },
    .{ .name = "test", .usage = "/test [filter]", .help = "Run the project's play tests." },
    .{ .name = "events", .usage = "/events [kind]", .help = "The last 20 game events." },
    .{ .name = "replays", .usage = "/replays", .help = "The recordings in replays/, each with Replay." },
    .{ .name = "check", .usage = "/check", .help = "Validate the project." },
    .{ .name = "assets", .usage = "/assets [filter]", .help = "Every file in the project, with where-used counts." },
    .{ .name = "input", .usage = "/input [filter]", .help = "Every action, what pushes it, and what it reads right now." },
    .{ .name = "settings", .usage = "/settings", .help = "The editor's settings and this project's." },
    .{ .name = "camera", .usage = "/camera", .help = "Saved camera views (" ++ mod_name ++ "+1..9): go to, rename, save over, delete." },
    .{ .name = "prefabs", .usage = "/prefabs", .help = "Every prefab and where it is used; drag one onto the picture, or make one from the selection." },
    .{ .name = "sounds", .usage = "/sounds", .help = "The sound designer: a preset or a mood, sliders, Play to hear it, Save to keep it." },
    .{ .name = "graph", .usage = "/graph", .help = "The selected character's animation state machine as boxes and arrows, lit as it plays." },
    .{ .name = "theme", .usage = "/theme [clean|pixel|rounded]", .help = "Restyle game screens; with a preset, apply it at once." },
    .{ .name = "style", .usage = "/style [name]", .help = "The art styles as swatches to pick by eye; with a name, dress the game in it at once." },
    .{ .name = "screens", .usage = "/screens", .help = "Open a menu or HUD for editing, or return to the game scene." },
    .{ .name = "scenes", .usage = "/scenes", .help = "Every scene file: open, load under, start, new, duplicate, rename." },
    .{ .name = "publish", .usage = "/publish", .help = "Build a release (version, changelog, each ticked platform's game with its icon) and upload it to itch.io." },
    .{ .name = "upgrade", .usage = "/upgrade", .help = "Try the project on this zigame on a copy, see every difference worst first, then take it as one checkpoint or leave it." },
    .{ .name = "history", .usage = "/history [filter]", .help = "Every checkpoint, with rollback, versions and forks." },
    .{ .name = "versions", .usage = "/versions", .help = "Named versions and forks." },
    .{ .name = "undo", .usage = "/undo", .help = "Revert the last checkpoint." },
    .{ .name = "clear", .usage = "/clear", .help = "Clear the chat history." },
    .{ .name = "new", .usage = "/new <name>", .help = "Spawn an empty entity." },
    .{ .name = "ui-dump", .usage = "/ui-dump", .help = "Write this frame's widget tree and lint findings to .zigame/ui/." },
    .{ .name = "login", .usage = "/login", .help = "Sign the agent in again: its own sign-in, in your browser." },
    .{ .name = "accounts", .usage = "/accounts", .help = "Your accounts with each agent: sign in, sign out, add another, change one." },
    .{ .name = "logout", .usage = "/logout", .help = "The same page, for its Sign out." },
    .{ .name = "features", .usage = "/features [words]", .help = "What zigame can do: every feature, how it is done, and a button that shows it to you." },
    .{ .name = "tour", .usage = "/tour [making|playing|agent|sharing]", .help = "A short tour of the window, or of what zigame can do there. Any other words show the feature they mean: /tour split screen." },
    .{ .name = "help", .usage = "/help [words]", .help = "List these commands, or look something up: /help trailer." },
};

/// `/` completions for `query`, into `out`. Same shape as `mentionCandidates`,
/// and the same order: the command whose name IS the query first. The
/// built-ins come before the ops doors (`slash_commands.commands`) in each
/// pass, and an ops door a built-in shares a name with (`/theme`) shows once,
/// as the built-in.
pub fn commandCandidates(query: []const u8, out: []Candidate) usize {
    var count: usize = 0;
    for (match_passes) |exact_pass| {
        for (commands) |command| {
            if (count == out.len) return count;
            if (!prefixMatch(command.name, query)) continue;
            if (exactMatch(command.name, query) != exact_pass) continue;
            out[count] = .{ .kind = .command, .name = command.name, .usage = command.usage, .help = command.help };
            count += 1;
        }
        for (&slash_commands.commands) |*command| {
            if (count == out.len) return count;
            if (isBuiltin(command.name)) continue;
            if (!prefixMatch(command.name, query)) continue;
            if (exactMatch(command.name, query) != exact_pass) continue;
            out[count] = .{ .kind = .command, .name = command.name, .usage = command.usage, .help = slash_commands.oneLine(command) };
            count += 1;
        }
    }
    return count;
}

/// A `/command` parsed from a full (already-trimmed) composer message —
/// deliberately independent of the popup, so typing the whole command by
/// hand (`/step 30` then Enter) works without ever opening it.
pub const ParsedCommand = union(enum) {
    play,
    pause,
    stop,
    /// Frames to advance (default 1; a non-numeric or missing argument also
    /// defaults to 1 rather than failing the command).
    step: u32,
    screenshot,
    /// Run the play tests; the argument is `run_tests`'s `filter` ("" runs all).
    run_tests: []const u8,
    /// Show the last events; the argument is an event kind ("" is every kind).
    events: []const u8,
    /// The recordings in `replays/` as cards, each with Attach and Replay.
    replays,
    check,
    /// Open the `/assets` sheet over the preview; the argument pre-fills its
    /// filter, so `/assets unused` opens on exactly the deletable files.
    assets: []const u8,
    /// Open the `/input` sheet over the preview; the argument pre-fills its
    /// filter, so `/input jump` opens on one action.
    input: []const u8,
    /// Open the `/settings` sheet over the preview.
    settings,
    /// Open it on Coding agents: the person's accounts, each with its sign-in and sign-out.
    accounts,
    /// Open the `/camera` sheet: the saved camera views.
    camera,
    /// Open the `/prefabs` sheet: every prefab, drag one out, make one.
    prefabs,
    /// Open the `/sounds` sheet: the sound designer (docs/AUDIO.md).
    sounds,
    /// Open the state graph sheet on the selected character's machine
    /// (docs/EDITOR.md → "The state graph").
    graph,
    theme,
    /// Open the `/style` sheet: every art style as a rendered swatch.
    style,
    screens,
    /// Open the `/scenes` sheet: the scene files.
    scenes,
    /// Open the `/publish` sheet: build a release, upload it.
    publish,
    /// Open the `/upgrade` card: an upgrade tried on a copy, then taken or left.
    upgrade,
    /// Open the `/history` sheet on the checkpoints; the argument pre-fills
    /// its filter ("" leaves it empty).
    history: []const u8,
    /// Open the same sheet on the versions tab.
    versions,
    undo,
    /// Clear the chat history.
    clear,
    /// Write the live frame's widget tree (and the lint over it) to
    /// `.zigame/ui/` — the editor's own layout, at the real display scale,
    /// which is the one thing a headless dump cannot measure
    /// (docs/TESTING.md -> "The UI dump and lint").
    ui_dump,
    /// Name for the spawned entity ("" when none was given; the caller picks
    /// a default).
    new: []const u8,
    /// Sign the agent in again, on purpose (`ChatPane.signInAgain`); `/signin`
    /// says the same.
    login,
    /// Open the sheet "What zigame can do", on what the words after it find.
    features: []const u8,
    /// Start the tour, with the words after it: a chapter's or a feature's name
    /// (`editor/tour.zig`).
    tour: []const u8,
    /// What to look up ("photo to 3d"); "" lists the commands.
    help: []const u8,
    /// The bare word after `/` that matched no built-in (or `theme` with an
    /// argument): the pane tries the ops doors (`slash_commands.zig`) next.
    unknown: []const u8,
};

/// Parse `text` as a `/command`. Null when `text` does not start with `/` —
/// the gate for "is this a command message at all".
pub fn parseCommand(text: []const u8) ?ParsedCommand {
    if (text.len == 0 or text[0] != '/') return null;
    const rest = text[1..];
    const space = std.mem.indexOfAny(u8, rest, " \t\r\n");
    const head = if (space) |index| rest[0..index] else rest;
    const tail = std.mem.trim(u8, if (space) |index| rest[index + 1 ..] else "", " \t\r\n");
    if (std.mem.eql(u8, head, "play")) return .play;
    if (std.mem.eql(u8, head, "pause")) return .pause;
    if (std.mem.eql(u8, head, "stop")) return .stop;
    if (std.mem.eql(u8, head, "step")) {
        const frames = if (tail.len > 0) (std.fmt.parseInt(u32, tail, 10) catch 1) else 1;
        return .{ .step = @max(frames, 1) };
    }
    if (std.mem.eql(u8, head, "screenshot")) return .screenshot;
    if (std.mem.eql(u8, head, "test")) return .{ .run_tests = tail };
    if (std.mem.eql(u8, head, "events")) return .{ .events = tail };
    if (std.mem.eql(u8, head, "replays")) return .replays;
    if (std.mem.eql(u8, head, "check")) return .check;
    if (std.mem.eql(u8, head, "assets")) return .{ .assets = tail };
    if (std.mem.eql(u8, head, "input")) return .{ .input = tail };
    if (std.mem.eql(u8, head, "settings")) return .settings;
    if (std.mem.eql(u8, head, "camera")) return .camera;
    if (std.mem.eql(u8, head, "prefabs")) return .prefabs;
    if (std.mem.eql(u8, head, "sounds")) return .sounds;
    if (std.mem.eql(u8, head, "graph")) return .graph;
    // `/theme` alone is the sheet; `/theme pixel` is the `set_theme` door.
    if (std.mem.eql(u8, head, "theme")) return if (tail.len == 0) .theme else .{ .unknown = head };
    // `/style` alone is the swatch sheet; `/style toon` is the `set_art_style` door.
    if (std.mem.eql(u8, head, "style")) return if (tail.len == 0) .style else .{ .unknown = head };
    if (std.mem.eql(u8, head, "screens")) return .screens;
    if (std.mem.eql(u8, head, "scenes")) return .scenes;
    if (std.mem.eql(u8, head, "publish")) return .publish;
    if (std.mem.eql(u8, head, "upgrade")) return .upgrade;
    if (std.mem.eql(u8, head, "history")) return .{ .history = tail };
    if (std.mem.eql(u8, head, "versions")) return .versions;
    if (std.mem.eql(u8, head, "undo")) return .undo;
    if (std.mem.eql(u8, head, "clear")) return .clear;
    if (std.mem.eql(u8, head, "new")) return .{ .new = tail };
    if (std.mem.eql(u8, head, "ui-dump")) return .ui_dump;
    if (std.mem.eql(u8, head, "login") or std.mem.eql(u8, head, "signin")) return .login;
    if (std.mem.eql(u8, head, "accounts") or std.mem.eql(u8, head, "logout") or std.mem.eql(u8, head, "signout")) return .accounts;
    if (std.mem.eql(u8, head, "tour")) return .{ .tour = tail };
    if (std.mem.eql(u8, head, "features")) return .{ .features = tail };
    if (std.mem.eql(u8, head, "help")) return .{ .help = tail };
    return .{ .unknown = head };
}

// ─── Mention tokens in finished text ────────────────────────────────────────

/// One `@token` found in already-typed text (a sent message, or a message
/// being re-scanned to draw its chips).
pub const MentionToken = struct {
    /// The whole token as typed, e.g. "@Cube" or "@Cube#3".
    raw: []const u8,
    /// The bare name, before any `#id`.
    name: []const u8,
    /// The `#id` suffix, when present and made only of digits.
    id: ?Entity,
    start: usize,
    end: usize,
};

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

fn isAllDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }
    return true;
}

/// The next `@token` in `text` at or after `from`, or null. A mention starts
/// at the beginning of `text` or right after whitespace (so `user@host` is
/// never one) and runs to the next whitespace or the end of `text`.
pub fn nextMentionToken(text: []const u8, from: usize) ?MentionToken {
    var index = from;
    while (index < text.len) : (index += 1) {
        if (text[index] != '@') continue;
        if (index != 0 and !isSpace(text[index - 1])) continue;
        var end = index + 1;
        while (end < text.len and !isSpace(text[end])) end += 1;
        const raw = text[index..end];
        const body = raw[1..];
        if (body.len == 0) continue; // a lone "@" names nothing
        var name = body;
        var id: ?Entity = null;
        if (std.mem.indexOfScalar(u8, body, '#')) |hash| {
            const id_text = body[hash + 1 ..];
            if (isAllDigits(id_text)) {
                if (std.fmt.parseInt(Entity, id_text, 10) catch null) |parsed| {
                    id = parsed;
                    name = body[0..hash];
                }
            }
        }
        return .{ .raw = raw, .name = name, .id = id, .start = index, .end = end };
    }
    return null;
}

// ─── Resolution: mentions → "Context:" sections ─────────────────────────────

/// Distinct mentions resolved into one message (also `max_candidates`, so a
/// popup listing 8 rows can never resolve into more sections than that).
pub const max_mentions = max_candidates;
/// Total bytes the resolved sections may add to one message's context.
pub const max_context_bytes = 16 * 1024;

const ResolvedTarget = union(enum) {
    entity: Entity,
    scene,
    screenshot,
    errors,
};

/// What a token names: an entity (`#id` exact match first, else the first
/// entity in `entities` order whose name matches — deterministic, but an
/// ambiguous plain `@Name` picks only one of several candidates), or one of
/// the three special mentions. Null when nothing in `entities` matches and
/// the name is not special (the mention is silently skipped, not an error —
/// typos in a long message must not break the whole turn).
fn classify(entities: []const ops_api.EntitySummary, token: MentionToken) ?ResolvedTarget {
    if (std.ascii.eqlIgnoreCase(token.name, "scene")) return .scene;
    if (std.ascii.eqlIgnoreCase(token.name, "screenshot")) return .screenshot;
    if (std.ascii.eqlIgnoreCase(token.name, "errors")) return .errors;
    if (token.id) |id| {
        for (entities) |entity| {
            if (entity.id == id) return .{ .entity = id };
        }
    }
    for (entities) |entity| {
        if (std.ascii.eqlIgnoreCase(entity.name, token.name)) return .{ .entity = entity.id };
    }
    return null;
}

/// A short, stable key for the "already resolved this one" dedupe set.
fn targetKey(buffer: []u8, target: ResolvedTarget) []const u8 {
    return switch (target) {
        .entity => |id| std.fmt.bufPrint(buffer, "entity:{d}", .{id}) catch "entity",
        .scene => "scene",
        .screenshot => "screenshot",
        .errors => "errors",
    };
}

/// One target's section, written to `writer` with a trailing newline.
/// `.screenshot` and `.entity`/`.scene` (via `getEntity`/`listEntities`) touch
/// `session`; a failure becomes one "unavailable (reason)" line rather than
/// aborting the rest of the message's context.
fn writeSection(arena: Allocator, writer: *std.Io.Writer, session: *Session, entities: []const ops_api.EntitySummary, target: ResolvedTarget) !void {
    switch (target) {
        .entity => |id| {
            const detail = session.ops().getEntity(arena, id) catch |err| {
                try writer.print("entity {d}: unavailable ({s})\n", .{ id, @errorName(err) });
                return;
            };
            const name = if (detail.name.len > 0) detail.name else "(unnamed)";
            try writer.print("{s} ({d}): {s}\n", .{ name, id, detail.components_json });
        },
        .scene => {
            try writer.writeAll("scene:\n");
            for (entities) |entity| {
                try writer.print("- {d} {s} (", .{ entity.id, entity.name });
                for (entity.components, 0..) |component, index| {
                    if (index > 0) try writer.writeAll(", ");
                    try writer.writeAll(component);
                }
                try writer.writeAll(")\n");
            }
        },
        .screenshot => {
            const path = session.defaultScreenshotPath(arena) catch |err| {
                try writer.print("screenshot: unavailable ({s})\n", .{@errorName(err)});
                return;
            };
            var lacks_light = false;
            session.ops().screenshot(.{ .path = path, .lacks_light = &lacks_light }) catch |err| {
                try writer.print("screenshot: unavailable ({s})\n", .{picture_errors.words(err)});
                return;
            };
            try writer.print("fresh screenshot: {s}\n", .{path});
            if (lacks_light) try writer.writeAll(ops_api.late_light ++ "\n");
        },
        .errors => {
            const failures = session.scriptErrors();
            if (failures.len == 0) {
                try writer.writeAll("script errors: none\n");
                return;
            }
            try writer.writeAll("script errors:\n");
            for (failures) |failure| {
                const location = if (failure.line) |line|
                    try std.fmt.allocPrint(arena, "{s}:{d}", .{ failure.path, line })
                else
                    failure.path;
                try writer.print("- {s}: {s}: {s}\n", .{
                    location,
                    conversation.phaseLabel(failure.phase),
                    conversation.stripLocationPrefix(failure.message, failure.path),
                });
            }
        },
    }
}

/// Resolve every `@mention` in `text` into one "Context:" section each,
/// written to `writer`: an
/// entity mention becomes `Name (id): <getEntity component JSON>`; `@scene`
/// the whole `listEntities` summary; `@screenshot` takes a fresh screenshot
/// and names its path; `@errors` every script failure since the last Stop.
/// The same resolved target mentioned more than once counts once. Stops at
/// `max_mentions` distinct targets or `max_context_bytes` written, whichever
/// comes first — a section that alone would exceed the byte cap is dropped
/// whole rather than truncated mid-JSON — and appends one note line when
/// either cap was hit. Returns how many sections were written.
pub fn resolveMentions(gpa: Allocator, session: *Session, text: []const u8, writer: *std.Io.Writer) !usize {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const entities = session.ops().listEntities(arena) catch &.{};

    var seen_storage: [max_mentions][24]u8 = undefined;
    var seen: [max_mentions][]const u8 = undefined;
    var seen_count: usize = 0;
    var written: usize = 0;
    var bytes_written: usize = 0;
    var hit_count_cap = false;
    var hit_byte_cap = false;

    var pos: usize = 0;
    while (nextMentionToken(text, pos)) |token| {
        pos = token.end;
        const target = classify(entities, token) orelse continue;

        var key_buffer: [24]u8 = undefined;
        const key = targetKey(&key_buffer, target);
        var already = false;
        for (seen[0..seen_count]) |existing| {
            if (std.mem.eql(u8, existing, key)) {
                already = true;
                break;
            }
        }
        if (already) continue;
        if (seen_count == max_mentions) {
            hit_count_cap = true;
            break;
        }

        var section: std.Io.Writer.Allocating = .init(arena);
        try writeSection(arena, &section.writer, session, entities, target);
        const rendered = section.written();
        if (bytes_written + rendered.len > max_context_bytes) {
            hit_byte_cap = true;
            break;
        }
        try writer.writeAll(rendered);
        bytes_written += rendered.len;

        @memcpy(seen_storage[seen_count][0..key.len], key);
        seen[seen_count] = seen_storage[seen_count][0..key.len];
        seen_count += 1;
        written += 1;
    }
    if (hit_count_cap) try writer.print("(more @mentions were not included: over the {d}-mention cap)\n", .{max_mentions});
    if (hit_byte_cap) try writer.print("(more @mentions were not included: over the {d} KB cap)\n", .{max_context_bytes / 1024});
    return written;
}

// ─── The popup's geometry ────────────────────────────────────────

/// **One completion row's height**: the tallest font it draws plus its own
/// vertical padding, top and bottom.
pub fn popupRowHeight(text_height: f32, row_padding: f32) f32 {
    return text_height + row_padding * 2 + popup_row_slack;
}

/// Slack added to every row, in logical pixels.
///
/// ⚠ **A row that fits its font exactly renders clipped, or blank.** Measured
/// live at 175 % (2026-09-04) with the geometry logged from the running editor:
/// `Font.textHeight()` reports 13.37 logical for the 11 px face, the row's own
/// reported min size is 8 — its padding, the labels report ZERO — and a popup
/// sized to `13.37 + 8` drew the row's background and none of its text. Six
/// pixels of slack brought the text back clipped top and bottom; fourteen draws
/// it whole, for one row and for eight. So `textHeight()` is a floor on what a
/// label lays out at, not the answer, and there is nothing to measure our way
/// out of it: the widget that knows reports nothing.
///
/// Fourteen logical pixels is a hair of air in a floating panel and the
/// difference between reading a command and not.
pub const popup_row_slack: f32 = 14;

/// **How tall the completion popup must be** for `rows` rows of `row_height`,
/// inside a frame with `frame_padding` a side and a `border`.
///
/// ⚠ A `dvui.FloatingWidget` is GIVEN a rect and does not grow to fit its
/// children, so this number has to be arithmetic over the same values the rows
/// are drawn with. It used to be a hard-coded 26 px per row plus the wrong
/// padding constant, which is a couple of pixels short of what an 11 px mono
/// label with `space_2xs` above and below actually needs: every row of the `/`
/// popup was clipped top and bottom where it met the message list, on every
/// completion (gate run 2026-09-04). Deriving it from the font is what makes
/// that impossible rather than unlikely.
pub fn popupHeight(rows: usize, row_height: f32, frame_padding: f32, border: f32) f32 {
    const count: f32 = @floatFromInt(@max(rows, 1));
    return count * row_height + frame_padding * 2 + border * 2;
}

/// The rows a popup DRAWS: its candidates, plus one for the `N more…` footer
/// when the query matched more than the cap. Everything that sizes the popup
/// reads this, so the footer can never be the row that falls outside the rect
/// (a `FloatingWidget` is given its height and clips whatever does not fit).
pub fn popupRows(shown: usize, total: usize) usize {
    return shown + @intFromBool(hiddenMatches(total, shown) > 0);
}

test {
    _ = @import("mentions_tests.zig");
    // The popup's geometry needs a real dvui frame to measure a font in, so it
    // lives in its own file and is named here or it never runs.
    _ = @import("mention_popup_tests.zig");
    // One Enter runs a command typed in full, with the popup open: real keys
    // through the real chat pane.
    _ = @import("command_enter_tests.zig");
    // A `/` command for every ops door: the table, its tests and the popup.
    _ = @import("slash_commands.zig");
}
