//! **The engine's perf gate on this machine** (docs/TESTING.md): the scenarios it measures, the command line it takes, the
//! `zigame bench` invocation per scenario and what that bench's JSON answer
//! means. `main.zig` runs the processes; everything here is pure, so
//! `perf_check_tests.zig` holds it in the fast `zig build test`.
//!
//! A scenario is a project the driver makes fresh (a template, an example, or
//! the Phase 18 scale scene), a scene in it, a frame count, a render size and
//! how many runs a measurement keeps the best of. Its baseline is
//! `tests/perf/<name>.json`, written by `zigame bench --write-baseline` with
//! the machine, build and scenario in its header — so the same file compared
//! on another machine, or by a Debug zigame, answers "not here" rather than a
//! number.
const std = @import("std");

/// How the driver makes a scenario's project.
pub const Source = union(enum) {
    /// `zigame new <dir> --template <name>`.
    template: []const u8,
    /// `zigame new <dir> --example <name>`.
    example: []const u8,
    /// `zigame new <dir> --template empty`, then the fixtures tool's
    /// `--scale <dir>`: 10,000 static cubes and 500 scripted spheres.
    scale,
    /// `zigame new <dir> --template empty`, then the driver writes
    /// `sprites_scene_path` and `sprites_script_path` (`spritesScene`,
    /// `sprites_script`): `sprites_count` sprites that scripts move every
    /// step.
    sprites,

    /// The folder under the work directory; scenarios that share a project
    /// share it.
    pub fn folder(self: Source) []const u8 {
        return switch (self) {
            .template => |name| name,
            .example => |name| name,
            .scale => "scale",
            .sprites => "sprites",
        };
    }
};

/// One measured scenario.
pub const Scenario = struct {
    /// The baseline's file name (`tests/perf/<name>.json`) and the row label.
    name: []const u8,
    source: Source,
    scene: []const u8,
    frames: u32,
    /// Render every frame offscreen at this size (the GPU is then part of it).
    render: ?[2]u32 = null,
    /// Measurements per bench, each timing kept at its best.
    runs: u32 = default_runs,
    /// A new row whose first baseline is still to be recorded on the
    /// reference machine (the one every `tests/perf` file names): until then
    /// a compare says NO BASELINE for it, and the row drops this in the
    /// commit that adds the file.
    awaiting_baseline: bool = false,
};

/// Runs per measurement: noise only adds time, and the best of three runs
/// of one process is what a baseline records (docs/TESTING.md has the spread).
pub const default_runs: u32 = 3;

/// **Processes per scenario, at most** (`--attempts`). A recording keeps the
/// best of this many — so a burst from another application while one of them
/// ran does not become the baseline — and a compare whose TIMING went past
/// its floor is measured again in a fresh process, up to this many times,
/// before it is called a regression: the repository's rule for every
/// wall-clock gate ("a breach is re-measured before it is reported",
/// docs/TESTING.md). Noise only
/// ever adds time, so a real regression fails every attempt and a retry can
/// only rescue a false alarm. A count never gets a second attempt: it is
/// exact.
pub const default_attempts: u32 = 3;

/// The pause before a re-measurement, so a burst of someone else's work has
/// a chance to end.
pub const retry_pause_ms: u64 = 3000;

/// **Every scenario the gate measures.** The templates' and the examples'
/// start scenes as a player gets them, and the Phase 18 scale scene twice:
/// headless (the scripts and the world at 10,502 entities) and rendered at
/// 1080p (the batching, the GPU), and ten thousand moving sprites drawn at
/// 720p. Adding one is a row here plus
/// `perf-check -- --write --only <name> --reason "..."`.
pub const scenarios = [_]Scenario{
    .{ .name = "empty", .source = .{ .template = "empty" }, .scene = "scenes/main.json", .frames = 600 },
    .{ .name = "sandbox3d", .source = .{ .template = "sandbox3d" }, .scene = "scenes/main.json", .frames = 600 },
    .{ .name = "platformer", .source = .{ .template = "platformer" }, .scene = "scenes/main.json", .frames = 600 },
    .{ .name = "top_down_2d", .source = .{ .template = "top_down_2d" }, .scene = "scenes/main.json", .frames = 600 },
    .{ .name = "mushroom_forest", .source = .{ .example = "mushroom_forest" }, .scene = "scenes/main.json", .frames = 600 },
    .{ .name = "sky_climb", .source = .{ .example = "sky_climb" }, .scene = "scenes/main.json", .frames = 600 },
    .{ .name = "scale", .source = .scale, .scene = "scenes/scale.json", .frames = 300 },
    .{ .name = "scale_1080p", .source = .scale, .scene = "scenes/scale.json", .frames = 300, .render = .{ 1920, 1080 } },
    .{ .name = "sprites", .source = .sprites, .scene = sprites_scene_path, .frames = 300, .render = .{ 1280, 720 } },
    // The same sprites moved by `zigame.world.set_many`, one call per instance a step
    // (docs/SCRIPTING.md -> "Many entities in one call"); shares the `sprites` project.
    .{ .name = "sprites_batch", .source = .sprites, .scene = sprites_batch_scene_path, .frames = 300, .render = .{ 1280, 720 } },
};

/// **The many-sprites scenario** (2026-12-08): `sprites_count` sprites that
/// Lua moves every step, bouncing inside a 1280x720 view: the scripts'
/// writes, the sprites' sort and their per-sprite render work, where the
/// scale scene measures meshes. Untextured quads: the empty template ships
/// no picture.
pub const sprites_count: u32 = 10_000;
/// Script instances sharing the sprites: one script call runs under a
/// 5-million-instruction budget (docs/SCRIPTING.md → "The sandbox").
pub const sprites_groups: u32 = 20;
pub const sprites_scene_path = "scenes/sprites.json";
pub const sprites_script_path = "scripts/sprites.lua";
pub const sprites_script =
    \\-- scripts/sprites.lua -- written by perf-check (tools/perf_check/perf_check.zig).
    \\-- Instance `group` of `groups` spawns every groups-th of `count` sprites and moves
    \\-- them every step, bouncing inside a 1280x720 view.
    \\zigame.fields {
    \\  group = { 0, min = 0, max = 1000, step = 1, desc = "which share of the sprites this instance moves" },
    \\  groups = { 1, min = 1, max = 1000, step = 1, desc = "how many instances share them" },
    \\  count = { 10000, min = 0, max = 1000000, step = 1, desc = "sprites in all" },
    \\}
    \\
    \\local W, H = 1280, 720
    \\
    \\-- A fixed spread, so every run draws the same picture.
    \\local function spread(i, k)
    \\  local x = (i * 2654435761 + k * 40503) & 0xFFFFFFFF
    \\  x = x ~ (x >> 13)
    \\  x = (x * 1274126177) & 0xFFFFFFFF
    \\  x = x ~ (x >> 16)
    \\  return (x % 10000) / 10000
    \\end
    \\
    \\function on_start(self)
    \\  local sprites = {}
    \\  for i = math.tointeger(self.fields.group), math.tointeger(self.fields.count) - 1, math.tointeger(self.fields.groups) do
    \\    local x, y = spread(i, 1) * W - W / 2, spread(i, 2) * H - H / 2
    \\    local sprite = zigame.world.spawn("Sprite")
    \\    sprite:add("Transform", { position = { x, y, 0 } })
    \\    sprite:add("Sprite", { size = { 32, 32 }, color = { spread(i, 5), spread(i, 6), 1, 1 } })
    \\    sprites[#sprites + 1] = { x, y, spread(i, 3) * 500 - 250, spread(i, 4) * 500 - 250, sprite }
    \\  end
    \\  self.state.sprites = sprites
    \\end
    \\
    \\-- One table for every write: the position is all that changes.
    \\local write = { position = { 0, 0, 0 } }
    \\
    \\function on_update(self, dt)
    \\  local position = write.position
    \\  for _, s in ipairs(self.state.sprites) do
    \\    local x, y = s[1] + s[3] * dt, s[2] + s[4] * dt
    \\    if x < -W / 2 or x > W / 2 then
    \\      s[3] = -s[3]
    \\      x = math.max(-W / 2, math.min(W / 2, x))
    \\    end
    \\    if y < -H / 2 or y > H / 2 then
    \\      s[4] = -s[4]
    \\      y = math.max(-H / 2, math.min(H / 2, y))
    \\    end
    \\    s[1], s[2] = x, y
    \\    position[1], position[2] = x, y
    \\    s[5]:set("Transform", write)
    \\  end
    \\end
    \\
;

/// **The many-sprites scenario with the batch call** (2026-12-09): the same
/// sprites and spread, kept in lane arrays and written with one
/// `zigame.world.set_many` a step per instance, where `sprites_script` crosses
/// into the engine once per sprite. The pair shows what the batch call saves.
pub const sprites_batch_scene_path = "scenes/sprites_batch.json";
pub const sprites_batch_script_path = "scripts/sprites_batch.lua";
pub const sprites_batch_script =
    \\-- scripts/sprites_batch.lua -- written by perf-check (tools/perf_check/perf_check.zig).
    \\-- The sprites of scripts/sprites.lua, moved with one zigame.world.set_many a step.
    \\zigame.fields {
    \\  group = { 0, min = 0, max = 1000, step = 1, desc = "which share of the sprites this instance moves" },
    \\  groups = { 1, min = 1, max = 1000, step = 1, desc = "how many instances share them" },
    \\  count = { 10000, min = 0, max = 1000000, step = 1, desc = "sprites in all" },
    \\}
    \\
    \\local W, H = 1280, 720
    \\
    \\local function spread(i, k)
    \\  local x = (i * 2654435761 + k * 40503) & 0xFFFFFFFF
    \\  x = x ~ (x >> 13)
    \\  x = (x * 1274126177) & 0xFFFFFFFF
    \\  x = x ~ (x >> 16)
    \\  return (x % 10000) / 10000
    \\end
    \\
    \\function on_start(self)
    \\  local ids, xs, ys, vxs, vys = {}, {}, {}, {}, {}
    \\  for i = math.tointeger(self.fields.group), math.tointeger(self.fields.count) - 1, math.tointeger(self.fields.groups) do
    \\    local x, y = spread(i, 1) * W - W / 2, spread(i, 2) * H - H / 2
    \\    local sprite = zigame.world.spawn("Sprite")
    \\    sprite:add("Transform", { position = { x, y, 0 } })
    \\    sprite:add("Sprite", { size = { 32, 32 }, color = { spread(i, 5), spread(i, 6), 1, 1 } })
    \\    local n = #ids + 1
    \\    ids[n], xs[n], ys[n] = sprite.id, x, y
    \\    vxs[n], vys[n] = spread(i, 3) * 500 - 250, spread(i, 4) * 500 - 250
    \\  end
    \\  self.state.ids, self.state.xs, self.state.ys, self.state.vxs, self.state.vys = ids, xs, ys, vxs, vys
    \\end
    \\
    \\function on_update(self, dt)
    \\  local s = self.state
    \\  local xs, ys, vxs, vys = s.xs, s.ys, s.vxs, s.vys
    \\  for i = 1, #xs do
    \\    local x, y = xs[i] + vxs[i] * dt, ys[i] + vys[i] * dt
    \\    if x < -W / 2 or x > W / 2 then
    \\      vxs[i] = -vxs[i]
    \\      x = math.max(-W / 2, math.min(W / 2, x))
    \\    end
    \\    if y < -H / 2 or y > H / 2 then
    \\      vys[i] = -vys[i]
    \\      y = math.max(-H / 2, math.min(H / 2, y))
    \\    end
    \\    xs[i], ys[i] = x, y
    \\  end
    \\  zigame.world.set_many(s.ids, "Transform", "position", xs, ys)
    \\end
    \\
;

/// The sprites scenario's scene: an orthographic camera showing 1280x720
/// world units and `groups` instances of `script_path` (`sprites_script_path`
/// or `sprites_batch_script_path`).
pub fn spritesScene(arena: std.mem.Allocator, script_path: []const u8, count: u32, groups: u32) error{OutOfMemory}![]u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena,
        \\{
        \\  "zigame_scene": 1,
        \\  "entities": [
        \\    { "id": 0, "name": "Camera", "parent": null, "components": {
        \\      "Transform": { "position": [0, 0, 10], "rotation": [0, 0, 0, 1], "scale": [1, 1, 1] },
        \\      "Camera": { "mode": "orthographic", "fov": 60, "ortho_size": 360, "near": 0.1, "far": 100, "priority": 0, "active": true } } }
    );
    for (0..groups) |group| {
        try text.print(arena,
            \\,
            \\    {{ "id": {d}, "name": "Sprites {d}", "parent": null, "components": {{ "Script": {{ "path": "{s}", "enabled": true, "group": {d}, "groups": {d}, "count": {d} }} }} }}
        , .{ group + 1, group + 1, script_path, group, groups, count });
    }
    try text.appendSlice(arena, "\n  ]\n}\n");
    return text.items;
}

/// The scenario called `name`, or null.
pub fn find(name: []const u8) ?*const Scenario {
    for (&scenarios) |*scenario| {
        if (std.mem.eql(u8, scenario.name, name)) return scenario;
    }
    return null;
}

/// Where the checked-in baselines live, relative to the repository.
pub const default_baselines = "tests/perf";
/// Where the driver makes its projects (git-ignored, rebuilt every run).
pub const default_work = ".zig-cache/perf-check";
/// The environment variable `zigame bench` reads the test slowdown from.
pub const slowdown_variable = "ZIGAME_TEST_SLOWDOWN";

pub const usage =
    \\usage: zig build perf-check -Doptimize=ReleaseFast [-- options]
    \\  (no options)          compare every scenario with tests/perf/<name>.json
    \\  --write --reason R    re-record the baselines on this machine; R goes in
    \\                        each file's header and in the commit message
    \\  --only a,b            just these scenarios
    \\  --attempts N          processes per scenario (default 3): a recording
    \\                        keeps the best, a timing over its floor is
    \\                        re-measured before it is a regression
    \\  --inject S:MS         make system S wait MS milliseconds a frame (the
    \\                        test switch: the compare must then fail)
    \\  --list                print the scenarios and exit
    \\scenarios: empty sandbox3d platformer top_down_2d mushroom_forest sky_climb scale scale_1080p sprites sprites_batch
    \\
;

/// What the command line asked for.
pub const Options = struct {
    zigame: []const u8 = "",
    fixtures: []const u8 = "",
    baselines: []const u8 = default_baselines,
    work: []const u8 = default_work,
    write: bool = false,
    reason: []const u8 = "",
    /// Comma-separated scenario names; empty is all of them.
    only: []const u8 = "",
    /// `<system>:<milliseconds>` for `ZIGAME_TEST_SLOWDOWN`; empty is none.
    inject: []const u8 = "",
    /// Processes per scenario at most (`default_attempts`).
    attempts: u32 = default_attempts,
    list: bool = false,
    help: bool = false,

    /// Whether `scenario` is selected.
    pub fn selects(self: *const Options, scenario: *const Scenario) bool {
        if (self.only.len == 0) return true;
        var names = std.mem.tokenizeScalar(u8, self.only, ',');
        while (names.next()) |name| {
            if (std.mem.eql(u8, std.mem.trim(u8, name, " "), scenario.name)) return true;
        }
        return false;
    }
};

pub const ArgsError = error{
    MissingValue,
    UnknownArgument,
    WriteNeedsReason,
    UnknownScenario,
    InjectWhileWriting,
    InvalidAttempts,
};

/// Parse the driver's arguments (without the program name).
pub fn parseArgs(args: []const []const u8) ArgsError!Options {
    var options = Options{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        const valued = [_][]const u8{ "--zigame", "--fixtures", "--baselines", "--work", "--reason", "--only", "--inject", "--attempts" };
        var took_value = false;
        for (valued) |flag| {
            if (!std.mem.eql(u8, arg, flag)) continue;
            index += 1;
            if (index >= args.len) return error.MissingValue;
            const value = args[index];
            if (std.mem.eql(u8, flag, "--zigame")) options.zigame = value;
            if (std.mem.eql(u8, flag, "--fixtures")) options.fixtures = value;
            if (std.mem.eql(u8, flag, "--baselines")) options.baselines = value;
            if (std.mem.eql(u8, flag, "--work")) options.work = value;
            if (std.mem.eql(u8, flag, "--reason")) options.reason = value;
            if (std.mem.eql(u8, flag, "--only")) options.only = value;
            if (std.mem.eql(u8, flag, "--inject")) options.inject = value;
            if (std.mem.eql(u8, flag, "--attempts")) {
                options.attempts = std.fmt.parseInt(u32, value, 10) catch return error.InvalidAttempts;
                if (options.attempts == 0 or options.attempts > 10) return error.InvalidAttempts;
            }
            took_value = true;
            break;
        }
        if (took_value) continue;
        if (std.mem.eql(u8, arg, "--write")) {
            options.write = true;
        } else if (std.mem.eql(u8, arg, "--list")) {
            options.list = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            options.help = true;
        } else return error.UnknownArgument;
    }
    if (options.write and std.mem.trim(u8, options.reason, " ").len == 0) return error.WriteNeedsReason;
    // A baseline recorded with a system slowed on purpose would gate against
    // a lie from then on.
    if (options.write and options.inject.len != 0) return error.InjectWhileWriting;
    var names = std.mem.tokenizeScalar(u8, options.only, ',');
    while (names.next()) |name| {
        if (find(std.mem.trim(u8, name, " ")) == null) return error.UnknownScenario;
    }
    return options;
}

/// **The `zigame bench` command line for one scenario**: its scene, frames,
/// render size and runs spelled out (a compare refuses a baseline of another
/// scenario, so these are the file's own), JSON out, and either the compare
/// or the write against the baseline's absolute path. Allocated in `arena`.
pub fn benchArgv(arena: std.mem.Allocator, options: *const Options, scenario: *const Scenario, project_dir: []const u8, baseline_file: []const u8) error{OutOfMemory}![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ options.zigame, "bench", project_dir, "--scene", scenario.scene });
    try argv.appendSlice(arena, &.{ "--frames", try std.fmt.allocPrint(arena, "{d}", .{scenario.frames}) });
    if (scenario.render) |size| {
        try argv.appendSlice(arena, &.{ "--render", try std.fmt.allocPrint(arena, "{d}x{d}", .{ size[0], size[1] }) });
    }
    try argv.appendSlice(arena, &.{ "--runs", try std.fmt.allocPrint(arena, "{d}", .{scenario.runs}), "--json", "--baseline", baseline_file });
    if (options.write) {
        try argv.appendSlice(arena, &.{ "--write-baseline", "--reason", options.reason });
    } else {
        try argv.append(arena, "--compare");
    }
    return argv.toOwnedSlice(arena);
}

/// The `zigame new` command line that makes `source`'s project.
pub fn newArgv(arena: std.mem.Allocator, zigame: []const u8, source: Source, project_dir: []const u8) error{OutOfMemory}![]const []const u8 {
    return switch (source) {
        .template => |name| arena.dupe([]const u8, &.{ zigame, "new", project_dir, "--template", name }),
        .example => |name| arena.dupe([]const u8, &.{ zigame, "new", project_dir, "--example", name }),
        .scale, .sprites => arena.dupe([]const u8, &.{ zigame, "new", project_dir, "--template", "empty" }),
    };
}

/// What one `zigame bench --json` answered.
pub const Report = struct {
    ms_per_frame: f64 = 0,
    render_ms_per_frame: f64 = 0,
    allocations_per_frame: f64 = 0,
    entities: u32 = 0,
    regressed: bool = false,
    regressed_system: []const u8 = "",
    regressed_counter: []const u8 = "",
    regression_ratio: f64 = 0,
    baseline_ms_per_frame: ?f64 = null,
    baseline_allocations_per_frame: ?f64 = null,
    /// `compared`, `counts_only`, `refused`; empty when nothing was compared.
    verdict: []const u8 = "",
    note: []const u8 = "",
};

/// Read a `zigame bench --json` answer. Strings are allocated in `arena`.
pub fn parseReport(arena: std.mem.Allocator, text: []const u8) !Report {
    const start = std.mem.indexOfScalar(u8, text, '{') orelse return error.NoJson;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text[start..], .{ .allocate = .alloc_always });
    if (parsed != .object) return error.NoJson;
    const object = parsed.object;
    var report = Report{};
    report.ms_per_frame = number(object.get("ms_per_frame")) orelse 0;
    report.render_ms_per_frame = number(object.get("render_ms_per_frame")) orelse 0;
    report.allocations_per_frame = number(object.get("allocations_per_frame")) orelse 0;
    report.entities = std.math.lossyCast(u32, number(object.get("entities")) orelse 0);
    report.regressed = if (object.get("regressed")) |value| value == .bool and value.bool else false;
    report.regressed_system = string(object.get("regressed_system"));
    report.regressed_counter = string(object.get("regressed_counter"));
    report.regression_ratio = number(object.get("regression_ratio")) orelse 0;
    report.baseline_ms_per_frame = number(object.get("baseline_ms_per_frame"));
    report.baseline_allocations_per_frame = number(object.get("baseline_allocations_per_frame"));
    report.verdict = string(object.get("verdict"));
    report.note = string(object.get("note"));
    return report;
}

fn number(value: ?std.json.Value) ?f64 {
    const present = value orelse return null;
    return switch (present) {
        .float => |float| float,
        .integer => |integer| @floatFromInt(integer),
        .number_string => |digits| std.fmt.parseFloat(f64, digits) catch null,
        else => null,
    };
}

fn string(value: ?std.json.Value) []const u8 {
    const present = value orelse return "";
    return if (present == .string) present.string else "";
}

/// What a scenario's compare came to.
pub const Outcome = enum {
    /// Compared on this machine; nothing grew past its floor.
    ok,
    /// A timing past the scaled floor, or a count past the baseline.
    regressed,
    /// The baseline is another machine's: counts compared, timings not — the
    /// gate cannot say, so it does not pass.
    other_machine,
    /// Another build or scenario: nothing compared.
    refused,
    /// No baseline to compare with.
    missing,
    /// The bench itself failed (its exit code and stderr say why).
    failed,
    /// Written (`--write`).
    recorded,

    /// Whether the gate passes on it.
    pub fn passes(self: Outcome) bool {
        return self == .ok or self == .recorded;
    }
};

/// **Whether a compare is measured again**: only a TIMING over its floor
/// (a count is exact; a refusal or another machine will not change), and
/// only while attempts are left.
pub fn shouldRetry(outcome: Outcome, report: ?*const Report, attempt: u32, attempts: u32) bool {
    if (outcome != .regressed or attempt >= attempts) return false;
    const answer = report orelse return false;
    return answer.regressed_counter.len == 0;
}

/// Whether recording `candidate` beats the best so far: the lower frame
/// (the tick plus the render), because noise only adds time.
pub fn betterRecording(candidate: *const Report, best: ?*const Report) bool {
    const kept = best orelse return true;
    return candidate.ms_per_frame + candidate.render_ms_per_frame < kept.ms_per_frame + kept.render_ms_per_frame;
}

/// Classify one bench: its exit code and its answer.
pub fn classify(options: *const Options, exit_code: u8, report: ?*const Report) Outcome {
    const answer = report orelse return .failed;
    if (options.write) return if (exit_code == 0) .recorded else .failed;
    if (answer.baseline_ms_per_frame == null) return if (exit_code == 0) .missing else .failed;
    if (std.mem.eql(u8, answer.verdict, "refused")) return .refused;
    if (answer.regressed) return .regressed;
    if (std.mem.eql(u8, answer.verdict, "counts_only")) return .other_machine;
    return if (exit_code == 0) .ok else .failed;
}

/// One line per scenario: the measurement against its baseline and the
/// outcome, the reason on the next line when there is one.
pub fn writeRow(writer: *std.Io.Writer, scenario: *const Scenario, report: ?*const Report, outcome: Outcome) std.Io.Writer.Error!void {
    try writer.print("  {s:<16}", .{scenario.name});
    const answer = report orelse {
        try writer.print(" {s}\n", .{@tagName(outcome)});
        return;
    };
    const frame = answer.ms_per_frame + answer.render_ms_per_frame;
    try writer.print(" {d:>8.3} ms", .{frame});
    if (answer.baseline_ms_per_frame) |baseline| {
        const change = if (answer.ms_per_frame > 0 and baseline > 0) (answer.ms_per_frame / baseline - 1) * 100 else 0;
        try writer.print(" (tick {d:.3} vs {d:.3}, {s}{d:.1}%)", .{ answer.ms_per_frame, baseline, if (change >= 0) "+" else "", change });
    }
    try writer.print("  alloc {d:.1}", .{answer.allocations_per_frame});
    if (answer.baseline_allocations_per_frame) |baseline| try writer.print(" vs {d:.1}", .{baseline});
    switch (outcome) {
        .ok => try writer.writeAll("  ok\n"),
        .recorded => try writer.writeAll("  recorded\n"),
        .regressed => {
            if (answer.regressed_counter.len != 0) {
                try writer.print("  REGRESSION: {s} grew\n", .{answer.regressed_counter});
            } else {
                const which = if (answer.regressed_system.len != 0) answer.regressed_system else "the frame";
                try writer.print("  REGRESSION: {s} {d:.0}% slower\n", .{ which, answer.regression_ratio * 100 });
            }
        },
        .other_machine => try writer.writeAll("  NOT GATED: another machine\n"),
        .refused => try writer.writeAll("  REFUSED\n"),
        .missing => try writer.writeAll("  NO BASELINE\n"),
        .failed => try writer.writeAll("  FAILED\n"),
    }
    if (answer.note.len != 0 and outcome != .ok) try writer.print("      {s}\n", .{answer.note});
}
