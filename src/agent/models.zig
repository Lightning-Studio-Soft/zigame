//! **The models a provider's CLI accepts, and the reasoning efforts each takes**,
//! for the agent picker (`editor/chat_model_picker.zig`). Every entry's `value`
//! is a string the CLI's own `--model` / `-m` flag takes, and every effort one
//! its own effort setting takes; "the CLI's default" is not a value but the
//! absence of a choice (no flag at all), so the person's own configured model
//! is what a new project gets.
//!
//! Where each list comes from — never from memory:
//!
//! - **Claude Code**: the `models` of the answer to the `initialize` request the
//!   host sends at every spawn (`stream.startup_requests`): value, display name,
//!   description, and the effort levels each supports. Before any session has
//!   started, its family aliases (`--model <model>`: "an alias for the latest
//!   model (e.g. 'fable', 'opus', or 'sonnet')", and the binary's alias table)
//!   with the levels `--effort <level>` lists (2.1.346).
//! - **Codex CLI**: the catalog the CLI prints for `codex debug models`, with
//!   each model's `supported_reasoning_levels` and `default_reasoning_level`.
//!   Before a Codex session has started, the catalog bundled with the binary
//!   (`--bundled`: no network); once one has, the CLI's own live list, which
//!   is what the person's account offers (docs/PRIVACY.md → "What reaches the
//!   network"). Entries it marks `"visibility":"hide"` are kept as `hidden`,
//!   behind the picker's "Show more". A Codex without that command (or one
//!   that fails) offers only the default.
//! - **Gemini CLI**: the `availableModels` its session reports
//!   (`session/new`); before one, only the default. It takes no effort.
//! - **Antigravity CLI**: the options its session reports, with the levels
//!   each model takes; before one, only the default (`agy models` asks Google).
const std = @import("std");
const program_path = @import("../util/program_path.zig");
const child_run = @import("../util/child_run.zig");
const api = @import("api.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const log = @import("../util/log.zig").scoped(.agent);
const model_names = @import("model_names.zig");

/// Claude Code's family aliases, in the order the picker lists them.
pub const claude_aliases = [_][]const u8{ "fable", "opus", "sonnet", "haiku" };

/// What Claude Code's `--effort <level>` takes, as its `--help` lists them.
pub const claude_effort_levels = [_][]const u8{ "low", "medium", "high", "xhigh", "max" };

/// The Codex command that prints its bundled model catalog without touching the network.
pub const codex_catalog_args = [_][]const u8{ "debug", "models", "--bundled" };

/// The Codex command that prints the catalog its provider offers the person's
/// account: the CLI asks its own provider (network), so it runs only once the
/// person has started a Codex session.
pub const codex_live_catalog_args = [_][]const u8{ "debug", "models" };

/// Largest catalog read back (the 0.160 one is ~660 KB with every model's
/// instructions in it).
pub const max_catalog_bytes = 8 * 1024 * 1024;

/// Most models one list keeps, hidden ones included (the picker is a list, not a browser).
pub const max_models = 32;

/// Most effort levels one model keeps.
pub const max_efforts = 8;

/// Where a list came from, which the picker's header says.
pub const Source = enum {
    /// No list: the CLI's default only.
    none,
    /// Claude Code's family aliases, before any session answered `initialize`.
    aliases,
    /// The catalog bundled with the Codex binary.
    bundled,
    /// What the CLI's provider offers the person's account (Codex's live catalog).
    live,
    /// What a running session reported (Claude's `initialize`, Gemini's and
    /// Antigravity's `session/new`).
    session,
};

/// One model a CLI accepts.
pub const Model = struct {
    /// The CLI's `--model` / `-m` value.
    value: []const u8,
    /// What the picker shows; the value when the CLI gives no name.
    display_name: []const u8,
    /// The CLI's own one line about it, or empty.
    description: []const u8 = "",
    /// The full slug the value stands for, when the CLI says (Claude Code's
    /// `resolvedModel`: `opus` is `claude-opus-5-6`), else empty.
    resolved: []const u8 = "",
    /// The effort levels it takes, in the CLI's order; empty when it takes none.
    efforts: []const []const u8 = &.{},
    /// The level it uses when none is chosen, when the CLI says.
    default_effort: ?[]const u8 = null,
    /// The CLI hides it from its own picker: listed after "Show more".
    hidden: bool = false,
};

/// A provider's models. An owned list (made by a parser) is freed by `deinit`;
/// a static one (Claude's aliases, the empty list) is borrowed.
pub const ModelList = struct {
    arena: ?*std.heap.ArenaAllocator = null,
    /// The models, the CLI's listed ones first in its order, then its hidden ones.
    models: []const Model = &.{},
    /// The CLI's own entry for its default, when it says which that is
    /// (Claude's `default`, the model an Antigravity session opens on): its
    /// name, description and efforts. Never a `--model` value.
    default: ?Model = null,
    source: Source = .none,

    /// Release an owned list; a borrowed one is left alone.
    pub fn deinit(self: *ModelList) void {
        if (self.arena) |arena| {
            const child = arena.child_allocator;
            arena.deinit();
            child.destroy(arena);
        }
        self.* = .{};
    }

    /// The model whose value is `name`.
    pub fn find(self: ModelList, name: []const u8) ?Model {
        for (self.models) |model| {
            if (std.mem.eql(u8, model.value, name)) return model;
        }
        return null;
    }

    /// **What people call `slug`** (a `--model` value, or the slug a session
    /// reports it runs): the CLI's own name for it, with the version when the
    /// CLI's name leaves it out ("Opus" is "Opus 5.6"), else the slug read by
    /// `model_names`, else the slug. In `buffer`, or borrowed from this list or
    /// from `slug`: it lives as long as the three do.
    pub fn nameOf(self: ModelList, buffer: []u8, slug: []const u8) []const u8 {
        return if (self.find(slug)) |model| nameOfModel(buffer, model) else model_names.format(buffer, slug);
    }

    /// What the CLI's own default runs, when its list says; null when not.
    pub fn defaultName(self: ModelList, buffer: []u8) ?[]const u8 {
        const model = self.default orelse return null;
        return if (model_names.known(model.resolved)) model_names.format(buffer, model.resolved) else null;
    }

    /// Whether `name` is one of these models.
    pub fn contains(self: ModelList, name: []const u8) bool {
        return self.find(name) != null;
    }

    /// How many models the CLI lists (the hidden ones follow them).
    pub fn listedCount(self: ModelList) usize {
        var count: usize = 0;
        for (self.models) |model| count += @intFromBool(!model.hidden);
        return count;
    }

    /// **The effort levels `choice` takes** (null: the CLI's default). A model
    /// the list does not name takes none; the default takes what the CLI's own
    /// entry for it says, else only the levels every listed model takes — so
    /// a level the default model may not have is never offered.
    pub fn effortsFor(self: ModelList, choice: ?[]const u8, scratch: *[max_efforts][]const u8) []const []const u8 {
        if (choice) |name| {
            const model = self.find(name) orelse return &.{};
            return model.efforts;
        }
        if (self.default) |model| return model.efforts;
        var count: usize = 0;
        var first = true;
        for (self.models) |model| {
            if (model.hidden) continue;
            if (first) {
                first = false;
                for (model.efforts[0..@min(model.efforts.len, max_efforts)]) |level| {
                    scratch[count] = level;
                    count += 1;
                }
                continue;
            }
            var kept: usize = 0;
            for (scratch[0..count]) |level| {
                if (!hasLevel(model.efforts, level)) continue;
                scratch[kept] = level;
                kept += 1;
            }
            count = kept;
        }
        return scratch[0..count];
    }

    /// Whether `choice` (null: the default) takes `effort`.
    pub fn takesEffort(self: ModelList, choice: ?[]const u8, effort: []const u8) bool {
        var scratch: [max_efforts][]const u8 = undefined;
        return hasLevel(self.effortsFor(choice, &scratch), effort);
    }
};

/// `ModelList.nameOf` for one of its entries.
pub fn nameOfModel(buffer: []u8, model: Model) []const u8 {
    if (model_names.known(model.resolved)) return model_names.format(buffer, model.resolved);
    if (model.display_name.len > 0 and !std.mem.eql(u8, model.display_name, model.value)) return model.display_name;
    return model_names.format(buffer, model.value);
}

fn hasLevel(levels: []const []const u8, level: []const u8) bool {
    for (levels) |entry| {
        if (std.mem.eql(u8, entry, level)) return true;
    }
    return false;
}

const static_claude_models = blk: {
    var out: [claude_aliases.len]Model = undefined;
    for (claude_aliases, 0..) |alias, index| out[index] = .{ .value = alias, .display_name = alias, .efforts = &claude_effort_levels };
    break :blk out;
};

/// Claude Code's list before any session answered: its aliases, each with the
/// levels `--effort` takes.
pub const claude_static: ModelList = .{
    .models = &static_claude_models,
    .default = .{ .value = "default", .display_name = "Default", .efforts = &claude_effort_levels },
    .source = .aliases,
};

/// The models `provider`'s CLI at `executable` accepts before any session of
/// it reported its own: Claude's aliases; Codex's bundled catalog (a local
/// command, no network, no turn); nothing for Gemini and Antigravity. A missing
/// executable or a failed ask is an empty list — the picker then offers only
/// the CLI's default. Never an error but allocation.
pub fn list(allocator: Allocator, io: std.Io, provider: api.Provider, executable: ?[]const u8) Allocator.Error!ModelList {
    return switch (provider) {
        .claude => claude_static,
        .gemini, .antigravity => .{},
        .codex => blk: {
            const path = executable orelse break :blk .{};
            break :blk askCodex(allocator, io, path, false);
        },
    };
}

/// **Codex's catalog, asked of the CLI**: the bundled one (`live` false, no
/// network), or the one its provider offers the person's account (`live`:
/// the CLI goes to the network — call it only off the frame loop, once a
/// Codex session has started). Empty when the command fails.
pub fn askCodex(allocator: Allocator, io: std.Io, executable: []const u8, live: bool) Allocator.Error!ModelList {
    const args: []const []const u8 = if (live) &codex_live_catalog_args else &codex_catalog_args;
    var argv: [1 + codex_catalog_args.len][]const u8 = undefined;
    argv[0] = executable;
    for (args, 1..) |arg, index| argv[index] = arg;
    // A cmd.exe shim (npm's `claude.cmd`, `codex.cmd`) finds its bare `node` in the
    // working directory first unless told not to (util/program_path.zig).
    var child_environ = program_path.childEnviron(allocator) catch null;
    defer if (child_environ) |*map| map.deinit();
    const result = child_run.run(allocator, io, .{
        .argv = argv[0 .. 1 + args.len],
        .environ_map = if (child_environ) |*map| map else null,
        .stdout_limit = .limited(max_catalog_bytes),
        .stderr_limit = .limited(16 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(if (live) 30 else 10), .clock = .awake } },
        .create_no_window = true,
    }) catch |err| {
        log.info("codex model catalog not read ({s}); the picker offers the default only", .{@errorName(err)});
        return .{};
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!result.term.success()) {
        log.info("codex model catalog: the command failed; the picker offers the default only", .{});
        return .{};
    }
    var parsed = try parseCodexCatalog(allocator, result.stdout);
    if (parsed.models.len > 0) parsed.source = if (live) .live else .bundled;
    return parsed;
}

/// The models of a `codex debug models` catalog: its `"visibility":"list"`
/// ones in its order, then its hidden ones (`hidden`), each with its
/// reasoning levels. Anything unreadable is an empty list.
pub fn parseCodexCatalog(allocator: Allocator, bytes: []const u8) Allocator.Error!ModelList {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const root = std.json.parseFromSliceLeaky(Value, scratch.allocator(), bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    if (root != .object) return .{};
    const entries = root.object.get("models") orelse return .{};
    if (entries != .array) return .{};

    var builder = try Builder.init(allocator);
    errdefer builder.deinit();
    // Two passes: the listed models, then the hidden ones.
    for ([_]bool{ false, true }) |hidden_pass| {
        for (entries.array.items) |entry| {
            if (entry != .object) continue;
            const object = entry.object;
            const slug = stringField(object, "slug") orelse continue;
            const visibility = stringField(object, "visibility") orelse continue;
            const hidden = !std.mem.eql(u8, visibility, "list");
            if (hidden != hidden_pass) continue;
            var levels: [max_efforts][]const u8 = undefined;
            var level_count: usize = 0;
            if (object.get("supported_reasoning_levels")) |supported| if (supported == .array) {
                for (supported.array.items) |level| {
                    if (level != .object) continue;
                    const effort = stringField(level.object, "effort") orelse continue;
                    if (level_count == max_efforts) break;
                    levels[level_count] = effort;
                    level_count += 1;
                }
            };
            try builder.add(.{
                .value = slug,
                .display_name = stringField(object, "display_name") orelse slug,
                .description = stringField(object, "description") orelse "",
                .efforts = levels[0..level_count],
                .default_effort = stringField(object, "default_reasoning_level"),
                .hidden = hidden,
            });
        }
    }
    return builder.finish(null, if (builder.count() > 0) .bundled else .none);
}

/// **Claude Code's `initialize` answer's `models`**: its `default` entry is the
/// CLI's default (no `--model` flag), every other entry a value it takes, with
/// the effort levels it supports (none when `supportsEffort` is false).
pub fn fromClaudeModels(allocator: Allocator, models: Value) Allocator.Error!ModelList {
    if (models != .array) return .{};
    var builder = try Builder.init(allocator);
    errdefer builder.deinit();
    var default: ?Model = null;
    for (models.array.items) |entry| {
        if (entry != .object) continue;
        const object = entry.object;
        const value = stringField(object, "value") orelse continue;
        var levels: [max_efforts][]const u8 = undefined;
        var level_count: usize = 0;
        const supports = if (object.get("supportsEffort")) |flag| flag == .bool and flag.bool else false;
        if (supports) if (object.get("supportedEffortLevels")) |supported| if (supported == .array) {
            for (supported.array.items) |level| {
                if (level != .string or level_count == max_efforts) continue;
                levels[level_count] = level.string;
                level_count += 1;
            }
        };
        const model: Model = .{
            .value = value,
            .display_name = stringField(object, "displayName") orelse value,
            .description = stringField(object, "description") orelse "",
            .resolved = stringField(object, "resolvedModel") orelse "",
            .efforts = levels[0..level_count],
        };
        if (std.mem.eql(u8, value, "default")) {
            default = try builder.own(model);
            continue;
        }
        try builder.add(model);
    }
    if (builder.count() == 0 and default == null) {
        builder.deinit();
        return .{};
    }
    return builder.finish(default, .session);
}

/// **Gemini CLI's `session/new` answer's `models`**: `availableModels`, each a
/// `-m` value; it takes no effort.
pub fn fromGeminiModels(allocator: Allocator, models: ObjectMap) Allocator.Error!ModelList {
    const available = models.get("availableModels") orelse return .{};
    if (available != .array) return .{};
    var builder = try Builder.init(allocator);
    errdefer builder.deinit();
    for (available.array.items) |entry| {
        if (entry != .object) continue;
        const id = stringField(entry.object, "modelId") orelse continue;
        try builder.add(.{
            .value = id,
            .display_name = stringField(entry.object, "name") orelse id,
            .description = stringField(entry.object, "description") orelse "",
        });
    }
    if (builder.count() == 0) {
        builder.deinit();
        return .{};
    }
    return builder.finish(null, .session);
}

/// **Antigravity CLI's `session/new` answer**: its `configOptions` name each
/// model once, and `models.availableModels` once for each level it takes
/// (`<model>-<level>`), which is the only place the levels of a model that is
/// not running are said. The one it runs is the account's own default: a new
/// session and a resumed one both open on it, whatever was chosen before
/// (1.6.3, both run on 2026-12-23), and the choice is set after this answer.
/// A version without the options offers the default alone.
pub fn fromAntigravitySession(allocator: Allocator, result: ObjectMap) Allocator.Error!ModelList {
    const option = sessionOption(result, "model") orelse return .{};
    const offered = option.get("options") orelse return .{};
    if (offered != .array) return .{};
    const running = stringField(option, "currentValue") orelse "";
    const level = if (sessionOption(result, "thought_level")) |levels| stringField(levels, "currentValue") else null;
    var builder = try Builder.init(allocator);
    errdefer builder.deinit();
    for (offered.array.items) |entry| {
        if (entry != .object) continue;
        const value = stringField(entry.object, "value") orelse continue;
        var levels: [max_efforts][]const u8 = undefined;
        try builder.add(.{
            .value = value,
            .display_name = stringField(entry.object, "name") orelse value,
            .description = stringField(entry.object, "description") orelse "",
            .efforts = levelsOf(result, value, &levels),
            .default_effort = if (std.mem.eql(u8, value, running)) level else null,
        });
    }
    if (builder.count() == 0) {
        builder.deinit();
        return .{};
    }
    var default: ?Model = null;
    for (builder.models.items) |model| {
        if (!std.mem.eql(u8, model.value, running)) continue;
        default = model;
        default.?.value = "default";
    }
    return builder.finish(default, .session);
}

/// The entry `id` of a session answer's `configOptions`.
fn sessionOption(result: ObjectMap, id: []const u8) ?ObjectMap {
    const options = result.get("configOptions") orelse return null;
    if (options != .array) return null;
    for (options.array.items) |entry| {
        if (entry != .object) continue;
        if (std.mem.eql(u8, stringField(entry.object, "id") orelse "", id)) return entry.object;
    }
    return null;
}

/// The levels the answer names `model` with, the lowest first as the other
/// CLIs list theirs (this one starts with the highest).
fn levelsOf(result: ObjectMap, model: []const u8, buffer: *[max_efforts][]const u8) []const []const u8 {
    const known = [_][]const u8{ "minimal", "low", "medium", "high", "xhigh", "max" };
    const models = result.get("models") orelse return &.{};
    if (models != .object) return &.{};
    const available = models.object.get("availableModels") orelse return &.{};
    if (available != .array) return &.{};
    var count: usize = 0;
    // One pass for each level in its order, then one for any other.
    for (0..known.len + 1) |pass| {
        for (available.array.items) |entry| {
            if (entry != .object or count == buffer.len) continue;
            const id = stringField(entry.object, "modelId") orelse continue;
            if (id.len < model.len + 2 or !std.mem.startsWith(u8, id, model) or id[model.len] != '-') continue;
            const level = id[model.len + 1 ..];
            if (!isEffortSafe(level) or hasLevel(buffer[0..count], level)) continue;
            if (pass < known.len and !std.mem.eql(u8, level, known[pass])) continue;
            buffer[count] = level;
            count += 1;
        }
    }
    return buffer[0..count];
}

/// Copies models into one arena, refusing any value or level that could not
/// go on a command line.
const Builder = struct {
    arena: *std.heap.ArenaAllocator,
    models: std.ArrayList(Model) = .empty,

    fn init(allocator: Allocator) Allocator.Error!Builder {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        arena.* = .init(allocator);
        return .{ .arena = arena };
    }

    fn deinit(self: *Builder) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
    }

    fn count(self: *const Builder) usize {
        return self.models.items.len;
    }

    fn own(self: *Builder, model: Model) Allocator.Error!?Model {
        if (!isFlagSafe(model.value)) return null;
        const a = self.arena.allocator();
        var levels: std.ArrayList([]const u8) = .empty;
        for (model.efforts) |level| {
            if (!isEffortSafe(level)) continue;
            try levels.append(a, try a.dupe(u8, level));
        }
        const default_effort: ?[]const u8 = if (model.default_effort) |level|
            (if (isEffortSafe(level)) try a.dupe(u8, level) else null)
        else
            null;
        return .{
            .value = try a.dupe(u8, model.value),
            .display_name = try a.dupe(u8, clipped(model.display_name, 64)),
            .description = try a.dupe(u8, clipped(model.description, 240)),
            .resolved = try a.dupe(u8, clipped(model.resolved, 96)),
            .efforts = try levels.toOwnedSlice(a),
            .default_effort = default_effort,
            .hidden = model.hidden,
        };
    }

    fn add(self: *Builder, model: Model) Allocator.Error!void {
        if (self.models.items.len == max_models) return;
        const owned = try self.own(model) orelse return;
        try self.models.append(self.arena.allocator(), owned);
    }

    fn finish(self: *Builder, default: ?Model, source: Source) ModelList {
        return .{ .arena = self.arena, .models = self.models.items, .default = default, .source = source };
    }
};

/// `text` cut to at most `max` bytes on a code point.
fn clipped(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// A model name the editor will put in an argv: letters, digits and the
/// punctuation model names use. Anything else is refused, so a hand-edited
/// state file cannot smuggle a second flag in.
pub fn isFlagSafe(name: []const u8) bool {
    if (name.len == 0 or name.len > 96) return false;
    if (name[0] == '-') return false;
    for (name) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_' or byte == ':' or byte == '/' or byte == '[' or byte == ']';
        if (!ok) return false;
    }
    return true;
}

/// An effort level the editor will put in an argv (`--effort high`, `-c
/// model_reasoning_effort="high"`): lowercase letters only, so it can be
/// neither a flag nor break out of the quoted TOML string.
pub fn isEffortSafe(level: []const u8) bool {
    if (level.len == 0 or level.len > 16) return false;
    for (level) |byte| {
        if (byte < 'a' or byte > 'z') return false;
    }
    return true;
}

fn stringField(object: ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

test {
    _ = @import("model_names.zig");
    _ = @import("models_tests.zig");
}
