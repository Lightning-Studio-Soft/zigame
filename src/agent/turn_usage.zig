//! **What one turn cost and used**, from what the CLIs actually report.
//! Pure: no process, no
//! allocation, so the parsers and the editor's session share it and the tests
//! replay captured lines.
//!
//! Two things live here:
//!
//! - `Meter` — Claude Code reports money only as a **running total**
//!   (`total_cost_usd`: "cumulative across turns in streaming-input sessions —
//!   each result carries the running total so far … a resumed or forked
//!   session continues from the total its transcript saved … a mid-session
//!   /clear resets the running total", its own schema in 2.1.283). One turn's
//!   cost is therefore this result's total minus the last one's, and the meter
//!   is where that subtraction, and every way it can be unknowable, lives.
//! - `readUsage` — the per-turn token counts, under whichever field names a
//!   provider uses.
//!
//! Nothing here estimates. A turn whose cost cannot be known from the numbers
//! the CLI gave is `null`, and the caption shows no money for it.
const std = @import("std");
const api = @import("api.zig");

/// Turns a provider's running total into what each turn cost.
pub const Meter = struct {
    /// The running total the last result carried. Null when it is not known:
    /// a resumed conversation whose total the editor never saw (a state file
    /// written before the total was kept), until its first result arrives.
    baseline: ?f64 = 0,

    /// A conversation that starts now: nothing spent yet.
    pub fn fresh() Meter {
        return .{ .baseline = 0 };
    }

    /// A conversation resumed from a transcript whose running total was
    /// `saved` when the editor last saw it (null: never seen). The CLI
    /// continues from the transcript's total, so the first result after the
    /// resume already carries the earlier turns.
    pub fn resumed(saved: ?f64) Meter {
        return .{ .baseline = saved };
    }

    /// The cost of the turn whose result carried the running total `total`,
    /// or null when that cannot be known. Moves the baseline to `total` when
    /// the number is information.
    ///
    /// - An unknown baseline makes this turn unknown and `total` the baseline.
    /// - A **zero after money was spent** is a crash or startup-error result
    ///   ("may carry zeroed values"): no information, and the baseline stays
    ///   where it was so the next real result still measures from it.
    /// - A total **below** the baseline is a reset (a `/clear`, or a CLI that
    ///   began a new conversation): the turn cost what the new total says.
    pub fn observe(self: *Meter, total: f64) ?f64 {
        if (!std.math.isFinite(total) or total < 0) return null;
        const base = self.baseline orelse {
            if (total > 0) self.baseline = total;
            return null;
        };
        if (total == 0) {
            if (base > 0) return null;
            return 0;
        }
        self.baseline = total;
        if (total < base) return total;
        return total - base;
    }
};

/// The field names one provider reports a turn's tokens under. `input` fields
/// are summed (Claude Code splits its prompt into uncached, cache-read and
/// cache-write counts); `cached` names the part of that input the cache served.
pub const UsageFields = struct {
    input: []const []const u8,
    cached: []const []const u8 = &.{},
    output: []const []const u8,
};

/// Claude Code's `result.usage` (main loop only, per turn in a streaming
/// session — its schema says so): `input_tokens` is the UNcached part.
pub const claude_fields: UsageFields = .{
    .input = &.{ "input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens" },
    .cached = &.{"cache_read_input_tokens"},
    .output = &.{"output_tokens"},
};

/// Codex's `turn.completed.usage` (captured 2026-09-03): `input_tokens`
/// already includes `cached_input_tokens`.
pub const codex_fields: UsageFields = .{
    .input = &.{"input_tokens"},
    .cached = &.{"cached_input_tokens"},
    .output = &.{"output_tokens"},
};

/// The `usage` of a Gemini `session/prompt` answer (0.73.0, captured):
/// `inputTokens` includes the cached ones; thinking is billed as output and
/// counted apart.
pub const gemini_fields: UsageFields = .{
    .input = &.{"inputTokens"},
    .cached = &.{"cachedReadTokens"},
    .output = &.{ "outputTokens", "thoughtTokens" },
};

/// The same block of an Antigravity one (1.6.3, recorded): `inputTokens` is the
/// UNcached part, and `outputTokens` includes the thinking.
pub const antigravity_fields: UsageFields = .{
    .input = &.{ "inputTokens", "cachedReadTokens", "cachedWriteTokens" },
    .cached = &.{"cachedReadTokens"},
    .output = &.{"outputTokens"},
};

/// The token counts in `object` (a provider's usage block), or null when it
/// names none of `fields` — a provider that reports nothing gets nothing
/// invented for it.
pub fn readUsage(object: std.json.ObjectMap, fields: UsageFields) ?api.Usage {
    var found = false;
    var usage: api.Usage = .{};
    for (fields.input) |name| {
        if (count(object, name)) |value| {
            usage.input_tokens +|= value;
            found = true;
        }
    }
    for (fields.cached) |name| {
        if (count(object, name)) |value| usage.cached_input_tokens +|= value;
    }
    for (fields.output) |name| {
        if (count(object, name)) |value| {
            usage.output_tokens +|= value;
            found = true;
        }
    }
    return if (found) usage else null;
}

/// What two prompts of one turn used together, or null when neither was
/// counted.
pub fn together(first: ?api.Usage, second: ?api.Usage) ?api.Usage {
    const one = first orelse return second;
    const other = second orelse return one;
    return .{
        .input_tokens = one.input_tokens +| other.input_tokens,
        .cached_input_tokens = one.cached_input_tokens +| other.cached_input_tokens,
        .output_tokens = one.output_tokens +| other.output_tokens,
    };
}

/// Claude Code's `model_usage_since_last_result` (2.1.337, 2026-12-10): per
/// model, every token since the last `result`, a background subagent's
/// included (`result.usage` is the main loop's alone). The models' counts
/// summed, or null when the result has none.
pub const claude_model_fields: UsageFields = .{
    .input = &.{ "inputTokens", "cacheReadInputTokens", "cacheCreationInputTokens" },
    .cached = &.{"cacheReadInputTokens"},
    .output = &.{"outputTokens"},
};

pub fn readModelUsage(result: std.json.ObjectMap) ?api.Usage {
    const models = result.get("model_usage_since_last_result") orelse return null;
    if (models != .object) return null;
    var found = false;
    var usage: api.Usage = .{};
    var iterator = models.object.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* != .object) continue;
        const one = readUsage(entry.value_ptr.object, claude_model_fields) orelse continue;
        usage.input_tokens +|= one.input_tokens;
        usage.cached_input_tokens +|= one.cached_input_tokens;
        usage.output_tokens +|= one.output_tokens;
        found = true;
    }
    return if (found) usage else null;
}

fn count(object: std.json.ObjectMap, key: []const u8) ?u64 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .integer => |integer| if (integer >= 0) @intCast(integer) else null,
        .float => |float| if (float >= 0 and float < 1.8e19) @intFromFloat(float) else null,
        else => null,
    };
}

test {
    _ = @import("turn_usage_tests.zig");
}
